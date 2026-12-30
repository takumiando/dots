#include <gio/gio.h>
#include <glib/gstdio.h>
#include <rofi/mode-private.h>
#include <string.h>

/* Rofi exports these entry points but omits them from the plugin headers. */
Mode *script_mode_parse_setup(const char *str);
void rofi_view_reload(void);

/* Keep the update bits in sync with controls.sh. */
enum {
    UPDATE_SYSTEM = 1,
    UPDATE_VOLUME = 2,
    UPDATE_MIC = 4,
    UPDATE_BRIGHTNESS = 8,
    UPDATE_CONNECTIONS = 16,
    UPDATE_COMMAND = 2,
};

static GSubprocess *events;
static GString *event_lines;
static GSubprocess *connections;
static gboolean connections_changed;
static const char *script_path;
static char *cache_dir;
static char *brightness;
static guint timer;
static unsigned int ticks;
static Mode *script;

static gboolean brightness_changed(void)
{
    const char *path = g_getenv("WAYBAR_BACKLIGHT");
    char *value = NULL;
    if (!path)
        return FALSE;
    g_file_get_contents(path, &value, NULL, NULL);
    gboolean changed = g_strcmp0(brightness, value) != 0;
    g_free(brightness);
    brightness = value;
    return changed;
}

static unsigned int audio_changes(void)
{
    if (!events)
        return 0;

    GInputStream *stream = g_subprocess_get_stdout_pipe(events);
    char buffer[4096];
    gssize length = g_pollable_input_stream_read_nonblocking(
        G_POLLABLE_INPUT_STREAM(stream), buffer, sizeof(buffer), NULL, NULL);
    if (length == 0) {
        g_clear_object(&events);
        g_string_truncate(event_lines, 0);
    }
    if (length <= 0)
        return 0;

    g_string_append_len(event_lines, buffer, length);
    unsigned int changed = 0;
    char *line = event_lines->str;
    char *end;
    /* Keep partial lines for the next read and ignore client and stream events. */
    while ((end = strchr(line, '\n'))) {
        *end = '\0';
        if (strstr(line, " on sink #"))
            changed |= UPDATE_VOLUME;
        else if (strstr(line, " on source #"))
            changed |= UPDATE_MIC;
        else if (strstr(line, " on server "))
            changed |= UPDATE_VOLUME | UPDATE_MIC;
        line = end + 1;
    }
    g_string_erase(event_lines, 0, line - event_lines->str);
    return changed;
}

static void connections_ready(GObject *object, GAsyncResult *result, gpointer data)
{
    (void)data;
    GSubprocess *process = G_SUBPROCESS(object);
    char *output = NULL;
    gboolean complete = g_subprocess_communicate_utf8_finish(process, result, &output, NULL, NULL);
    if (process == connections) {
        connections_changed = complete && g_subprocess_get_successful(process) && output && *output;
        g_clear_object(&connections);
    }
    g_free(output);
}

static void subscribe_audio(void)
{
    events = g_subprocess_new(G_SUBPROCESS_FLAGS_STDOUT_PIPE, NULL,
                              "env", "LC_ALL=C", "pactl", "subscribe", NULL);
}

static gboolean refresh(gpointer data)
{
    Mode *sw = data;
    unsigned int changed = audio_changes();
    if (brightness_changed())
        changed |= UPDATE_BRIGHTNESS;
    if (connections_changed) {
        connections_changed = FALSE;
        changed |= UPDATE_CONNECTIONS;
    }

    if (++ticks == 20) {
        ticks = 0;
        changed |= UPDATE_SYSTEM;
        if (!events) {
            changed |= UPDATE_VOLUME | UPDATE_MIC;
            subscribe_audio();
        }
        if (!g_getenv("WAYBAR_BACKLIGHT"))
            changed |= UPDATE_BRIGHTNESS;
        /* Refresh network and Bluetooth off the main loop. */
        if (cache_dir && !connections) {
            connections = g_subprocess_new(G_SUBPROCESS_FLAGS_STDOUT_PIPE | G_SUBPROCESS_FLAGS_STDERR_SILENCE,
                                           NULL, "sh", script_path, "--connections", cache_dir, NULL);
            if (connections)
                g_subprocess_communicate_utf8_async(connections, NULL, NULL, connections_ready, NULL);
        }
    }
    if (changed && mode_get_num_entries(sw)) {
        /* Pass the update bits as ROFI_RETV = 12 + changed. */
        char *input = g_strdup("");
        mode_result(sw, MENU_CUSTOM_COMMAND | (UPDATE_COMMAND + changed), &input, 0);
        g_free(input);
        rofi_view_reload();
    }
    return G_SOURCE_CONTINUE;
}

static void stop(Mode *sw)
{
    if (timer)
        g_source_remove(timer);
    timer = 0;
    if (events) {
        g_subprocess_force_exit(events);
        g_clear_object(&events);
    }
    if (connections) {
        g_subprocess_force_exit(connections);
        g_clear_object(&connections);
    }
    if (cache_dir) {
        GDir *dir = g_dir_open(cache_dir, 0, NULL);
        if (dir) {
            const char *name;
            while ((name = g_dir_read_name(dir))) {
                char *path = g_build_filename(cache_dir, name, NULL);
                g_unlink(path);
                g_free(path);
            }
            g_dir_close(dir);
        }
        g_rmdir(cache_dir);
        g_clear_pointer(&cache_dir, g_free);
    }
    if (event_lines) {
        g_string_free(event_lines, TRUE);
        event_lines = NULL;
    }
    g_clear_pointer(&brightness, g_free);
    if (script) {
        script->_destroy(sw);
        script->free(script);
        script = NULL;
    }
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
    script_path = g_getenv("WAYBAR_CONTROLS_SCRIPT");
    if (!script_path)
        return FALSE;
    char *quoted_script = g_shell_quote(script_path);
    cache_dir = g_dir_make_tmp("waybar-controls-XXXXXX", NULL);
    char *cache_option = NULL;
    if (cache_dir) {
        char *quoted_dir = g_shell_quote(cache_dir);
        cache_option = g_strdup_printf(" --cache-dir %s", quoted_dir);
        g_free(quoted_dir);
    }
    char *command = g_strdup_printf("controls:sh %s --menu%s", quoted_script, cache_option ? cache_option : "");
    script = script_mode_parse_setup(command);
    g_free(command);
    g_free(cache_option);
    g_free(quoted_script);
    if (!script) {
        stop(sw);
        return FALSE;
    }
    sw->ed = script->ed;
    sw->_result = on_action;
    sw->_get_num_entries = script->_get_num_entries;
    sw->_get_display_value = script->_get_display_value;
    sw->_get_message = script->_get_message;
    sw->_token_match = script->_token_match;

    event_lines = g_string_new(NULL);
    subscribe_audio();
    ticks = 0;
    connections_changed = FALSE;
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
