#include <gio/gio.h>
#include <glib/gstdio.h>
#include <rofi/mode-private.h>
#include <stdio.h>
#include <string.h>

/* Rofi exports these entry points but omits them from the plugin headers. */
Mode *script_mode_parse_setup(const char *str);
void rofi_view_reload(void);

/* Keep the update bits in sync with controls.sh. */
enum {
    UPDATE_VOLUME = 2,
    UPDATE_MIC = 4,
    UPDATE_BRIGHTNESS = 8,
    UPDATE_CONNECTIONS = 16,
    UPDATE_COMMAND = 2,
};

enum { NETWORK = 1, BLUETOOTH = 2 };
static GSubprocess *events;
static GString *event_lines;
static GDBusConnection *bus;
static guint subscriptions[2], watches[2];
static guint known, online;
static guint pending;
static GSubprocess *connections;
static guint connection_timer;
static const char *script_path;
static char *cache_dir;
static char *brightness;
static guint system_timer, brightness_timer, audio_source;
static unsigned int samples;
static Mode *live;
static Mode *script;

static unsigned long long last_total, last_busy;
static char usage[32];

static gboolean sample_system(void)
{
    FILE *file = fopen("/proc/stat", "r");
    if (!file)
        return FALSE;
    unsigned long long user, nice, system, idle, wait, irq, softirq, steal;
    int fields = fscanf(file, "cpu %llu %llu %llu %llu %llu %llu %llu %llu",
                        &user, &nice, &system, &idle, &wait, &irq, &softirq, &steal);
    fclose(file);
    if (fields != 8)
        return FALSE;

    unsigned long long busy = user + nice + system + irq + softirq + steal;
    unsigned long long total = busy + idle + wait;
    gboolean valid = last_total && total > last_total && busy >= last_busy;
    unsigned long long elapsed = total - last_total, active = busy - last_busy;
    last_busy = busy;
    last_total = total;
    if (!valid || active > elapsed)
        return FALSE;

    file = fopen("/proc/meminfo", "r");
    if (!file)
        return FALSE;
    char line[128];
    unsigned long memory = 0, available = G_MAXULONG;
    while (fgets(line, sizeof(line), file)) {
        if (sscanf(line, "MemTotal: %lu", &memory) == 1)
            continue;
        if (sscanf(line, "MemAvailable: %lu", &available) == 1)
            break;
    }
    fclose(file);
    if (!memory || available > memory)
        return FALSE;

    char next[sizeof(usage)];
    g_snprintf(next, sizeof(next), "CPU %.0f%%  MEM %.0f%%",
               100.0 * active / elapsed, 100.0 * (memory - available) / memory);
    if (strcmp(usage, next) == 0)
        return FALSE;
    g_strlcpy(usage, next, sizeof(usage));
    return TRUE;
}

static char *display_value(const Mode *sw, unsigned int line, int *state, GList **attrs, int entry)
{
    // The third row has two 16ch value cells. Keep script mode's action and styling.
    char *value = script->_get_display_value(sw, line, state, attrs, entry);
    if (entry && usage[0] && (line == 7 || line == 8)) {
        g_free(value);
        return line == 7 ? g_strndup(usage, 16) : g_strdup(strlen(usage) > 16 ? usage + 16 : " ");
    }
    return value;
}

static void reload_rows(unsigned int changed)
{
    if (!changed || !mode_get_num_entries(live))
        return;
    /* Pass the update bits as ROFI_RETV = 12 + changed. */
    char *input = g_strdup("");
    mode_result(live, MENU_CUSTOM_COMMAND | (UPDATE_COMMAND + changed), &input, 0);
    g_free(input);
    rofi_view_reload();
}

static gboolean check_brightness(gpointer data)
{
    const char *path = data;
    char *value = NULL;
    g_file_get_contents(path, &value, NULL, NULL);
    if (g_strcmp0(brightness, value) != 0)
        reload_rows(UPDATE_BRIGHTNESS);
    g_free(brightness);
    brightness = value;
    return G_SOURCE_CONTINUE;
}

static gboolean audio_ready(GObject *object, gpointer data)
{
    (void)data;
    char buffer[4096];
    g_autoptr(GError) error = NULL;
    gssize length = g_pollable_input_stream_read_nonblocking(
        G_POLLABLE_INPUT_STREAM(object), buffer, sizeof(buffer), NULL, &error);
    if (g_error_matches(error, G_IO_ERROR, G_IO_ERROR_WOULD_BLOCK))
        return G_SOURCE_CONTINUE;
    if (length <= 0) {
        audio_source = 0;
        g_clear_object(&events);
        g_string_truncate(event_lines, 0);
        return G_SOURCE_REMOVE;
    }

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
    reload_rows(changed);
    return G_SOURCE_CONTINUE;
}

#define NM "org.freedesktop.NetworkManager"
#define BLUEZ "org.bluez"

static gboolean refresh_connections(gpointer data);

static void queue_connections(guint rows)
{
    pending |= rows;
    // Merge related signals, including ones received during a previous refresh.
    if (pending && cache_dir && !connections && !connection_timer)
        connection_timer = g_timeout_add(150, refresh_connections, NULL);
}

static void connections_ready(GObject *object, GAsyncResult *result, gpointer data)
{
    (void)data;
    GSubprocess *process = G_SUBPROCESS(object);
    g_autofree char *output = NULL;
    gboolean complete = g_subprocess_communicate_utf8_finish(process, result, &output, NULL, NULL);
    if (process != connections)
        return;
    g_clear_object(&connections);
    if (complete && g_subprocess_get_successful(process) && output && *output)
        reload_rows(UPDATE_CONNECTIONS);
    queue_connections(0);
}

static gboolean refresh_connections(gpointer data)
{
    (void)data;
    connection_timer = 0;
    const char *row = pending == NETWORK ? "network" : pending == BLUETOOTH ? "bluetooth" : "both";
    pending = 0;
    connections = g_subprocess_new(G_SUBPROCESS_FLAGS_STDOUT_PIPE | G_SUBPROCESS_FLAGS_STDERR_SILENCE,
                                   NULL, "sh", script_path, "--connections", cache_dir, row, NULL);
    if (connections)
        g_subprocess_communicate_utf8_async(connections, NULL, NULL, connections_ready, NULL);
    return G_SOURCE_REMOVE;
}

static void connection_signal(GDBusConnection *source, const char *sender, const char *path,
                              const char *interface, const char *signal, GVariant *params, gpointer data)
{
    (void)source;
    (void)sender;
    (void)path;
    guint row = GPOINTER_TO_UINT(data);
    if (g_str_equal(signal, "PropertiesChanged")) {
        if (!g_str_equal(interface, "org.freedesktop.DBus.Properties") ||
            !g_variant_is_of_type(params, G_VARIANT_TYPE("(sa{sv}as)")))
            return;
        // Ignore background scans, nearby access point strength and Bluetooth RSSI.
        static const char *network[] = {"State", "ActiveConnections", "PrimaryConnection",
            "ActiveAccessPoint", "AddressData", "Ip4Config", "Ip6Config", NULL};
        static const char *bluetooth[] = {"Powered", "Connected", NULL};
        g_autoptr(GVariant) changes = g_variant_get_child_value(params, 1);
        g_autoptr(GVariant) invalid = g_variant_get_child_value(params, 2);
        g_autofree const char **keys = g_variant_get_strv(invalid, NULL);
        for (const char **key = row == NETWORK ? network : bluetooth; *key; ++key) {
            g_autoptr(GVariant) value = g_variant_lookup_value(changes, *key, NULL);
            if (value || g_strv_contains(keys, *key)) {
                queue_connections(row);
                break;
            }
        }
    } else if (g_str_equal(signal, "InterfacesRemoved") || g_str_equal(signal, "InterfacesAdded")) {
        queue_connections(row);
    }
}

static void service_owner_changed(GDBusConnection *connection, const char *name,
                             const char *owner, gpointer data)
{
    (void)connection;
    (void)name;
    guint row = GPOINTER_TO_UINT(data);
    if (owner)
        online |= row;
    else
        online &= ~row;
    // The initial menu already queried both services.
    if (known & row)
        queue_connections(row);
    known |= row;
}

static void service_vanished(GDBusConnection *connection, const char *name, gpointer data)
{
    service_owner_changed(connection, name, NULL, data);
}

static void watch_connections(void)
{
    known = online = 0;
    bus = g_bus_get_sync(G_BUS_TYPE_SYSTEM, NULL, NULL);
    if (!bus)
        return;
    for (int i = 0; i < 2; i++) {
        const char *name = i ? BLUEZ : NM;
        gpointer row = GUINT_TO_POINTER(i ? BLUETOOTH : NETWORK);
        subscriptions[i] = g_dbus_connection_signal_subscribe(bus, name, NULL,
            i ? NULL : "PropertiesChanged", NULL, NULL, G_DBUS_SIGNAL_FLAGS_NONE,
            connection_signal, row, NULL);
        watches[i] = g_bus_watch_name_on_connection(bus, name, G_BUS_NAME_WATCHER_FLAGS_NONE,
            service_owner_changed, service_vanished, row, NULL);
    }
}

static void subscribe_audio(void)
{
    events = g_subprocess_new(G_SUBPROCESS_FLAGS_STDOUT_PIPE, NULL,
                              "env", "LC_ALL=C", "pactl", "subscribe", NULL);
    if (!events)
        return;
    GInputStream *stream = g_subprocess_get_stdout_pipe(events);
    GSource *source = g_pollable_input_stream_create_source(G_POLLABLE_INPUT_STREAM(stream), NULL);
    g_source_set_callback(source, G_SOURCE_FUNC(audio_ready), NULL, NULL);
    audio_source = g_source_attach(source, NULL);
    g_source_unref(source);
}

static gboolean sample_status(gpointer data)
{
    (void)data;
    if (sample_system())
        rofi_view_reload();
    if (!events) {
        reload_rows(UPDATE_VOLUME | UPDATE_MIC);
        subscribe_audio();
    }
    if (++samples == 5) {
        samples = 0;
        if (!brightness_timer) {
            // A display may have connected since the menu opened.
            g_autoptr(GDir) panels = g_dir_open("/sys/class/backlight", 0, NULL);
            if (panels && g_dir_read_name(panels))
                reload_rows(UPDATE_BRIGHTNESS);
        }
        if (cache_dir) {
            g_autofree char *path = g_build_filename(cache_dir, "network", NULL);
            g_autofree char *row = NULL;
            if (!bus || g_dbus_connection_is_closed(bus))
                queue_connections(NETWORK | BLUETOOTH);
            else if (!(online & NETWORK) ||
                     (g_file_get_contents(path, &row, NULL, NULL) && g_str_has_prefix(row, "Wi-Fi")))
                queue_connections(NETWORK);
        }
    }
    return G_SOURCE_CONTINUE;
}

static void stop(Mode *sw)
{
    g_clear_handle_id(&system_timer, g_source_remove);
    g_clear_handle_id(&brightness_timer, g_source_remove);
    g_clear_handle_id(&connection_timer, g_source_remove);
    g_clear_handle_id(&audio_source, g_source_remove);
    if (bus) {
        for (guint i = 0; i < G_N_ELEMENTS(subscriptions); i++) {
            g_bus_unwatch_name(watches[i]);
            g_dbus_connection_signal_unsubscribe(bus, subscriptions[i]);
        }
        g_clear_object(&bus);
    }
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
    live = NULL;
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
    sw->_get_display_value = display_value;
    sw->_get_message = script->_get_message;
    sw->_token_match = script->_token_match;

    live = sw;
    event_lines = g_string_new(NULL);
    subscribe_audio();
    pending = 0;
    watch_connections();
    last_total = last_busy = 0;
    usage[0] = 0;
    sample_system();
    samples = 0;
    system_timer = g_timeout_add(2000, sample_status, NULL);
    const char *path = g_getenv("WAYBAR_BACKLIGHT");
    if (path) {
        g_file_get_contents(path, &brightness, NULL, NULL);
        brightness_timer = g_timeout_add(250, check_brightness, (gpointer)path);
    }
    return script->_init(sw);
}

Mode mode = {
    .abi_version = ABI_VERSION,
    .name = "livecontrols",
    .type = MODE_TYPE_SWITCHER,
    ._init = start,
    ._destroy = stop,
};
