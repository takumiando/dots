#include <gio/gio.h>
#include <rofi/mode-private.h>
#include <string.h>

/* Rofi exports these entry points but omits them from the plugin headers. */
Mode *script_mode_parse_setup(const char *str);
void rofi_view_reload(void);

static GSubprocess *events;
static char *brightness;
static guint timer;
static Mode *script;

static gboolean brightness_changed(void)
{
    const char *path = g_getenv("WAYBAR_BACKLIGHT");
    char *value = NULL;
    if (!path || !g_file_get_contents(path, &value, NULL, NULL))
        return FALSE;
    gboolean changed = g_strcmp0(brightness, value) != 0;
    g_free(brightness);
    brightness = value;
    return changed;
}

static gboolean refresh(gpointer data)
{
    Mode *sw = data;
    static unsigned int ticks;
    gboolean changed = FALSE;
    if (events) {
        GInputStream *stream = g_subprocess_get_stdout_pipe(events);
        char buf[4096];
        gssize n = g_pollable_input_stream_read_nonblocking(
            G_POLLABLE_INPUT_STREAM(stream), buf, sizeof(buf) - 1, NULL, NULL);
        if (n > 0) {
            buf[n] = '\0';
            /* Ignore clients and streams created by the menu's own queries. */
            changed = strstr(buf, " on sink #") || strstr(buf, " on source #") ||
                      strstr(buf, " on server ");
        }
    }

    /* Refresh CPU and memory every two seconds while the menu is open. */
    if (++ticks == 20) {
        ticks = 0;
        changed = TRUE;
    }
    if ((brightness_changed() || changed) && mode_get_num_entries(sw)) {
        /* A custom action (ROFI_RETV=12) only redraws, never accepts a row. */
        char *input = g_strdup("");
        mode_result(sw, MENU_CUSTOM_COMMAND | 2, &input, 0);
        g_free(input);
        rofi_view_reload();
    }
    return G_SOURCE_CONTINUE;
}

static void stop(Mode *sw)
{
    g_source_remove(timer);
    if (events) {
        g_subprocess_force_exit(events);
        g_clear_object(&events);
    }
    g_clear_pointer(&brightness, g_free);
    script->_destroy(sw);
    script->free(script);
    sw->ed = NULL;
}

static ModeMode on_action(Mode *sw, int action, char **input, unsigned int line)
{
    /* Map right-click to ROFI_RETV=11 before script mode drops the custom flag. */
    if ((action & MENU_CUSTOM_ACTION) && (action & MENU_OK))
        action = MENU_CUSTOM_COMMAND | 1;
    return script->_result(sw, action, input, line);
}

static int start(Mode *sw)
{
    const char *command = g_getenv("WAYBAR_CONTROLS_MODE");
    if (!command)
        return FALSE;
    script = script_mode_parse_setup(command);
    if (!script)
        return FALSE;
    sw->ed = script->ed;
    sw->_result = on_action;
    sw->_get_num_entries = script->_get_num_entries;
    sw->_get_display_value = script->_get_display_value;
    sw->_get_message = script->_get_message;
    sw->_token_match = script->_token_match;

    events = g_subprocess_new(G_SUBPROCESS_FLAGS_STDOUT_PIPE, NULL,
                              "env", "LC_ALL=C", "pactl", "subscribe", NULL);
    brightness_changed();
    timer = g_timeout_add(100, refresh, sw);
    return script->_init(sw);
}

Mode mode = {
    .abi_version = ABI_VERSION,
    .name = "livecontrols",
    .type = MODE_TYPE_SWITCHER,
    ._init = start,
    ._destroy = stop,
};
