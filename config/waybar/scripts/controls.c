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
static guint subscriptions[4];
static gulong route_handler;
static guint pending;
static GSubprocess *connections;
static gboolean connections_changed;
static const char *script_path;
static char *cache_dir;
static char *brightness;
static guint timer;
static unsigned int ticks;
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

#define NM "org.freedesktop.NetworkManager"
#define BLUEZ "org.bluez"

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
                pending |= row;
                break;
            }
        }
    } else if (g_str_equal(signal, "NameOwnerChanged") ||
               g_str_equal(signal, "InterfacesRemoved") || g_str_equal(signal, "InterfacesAdded")) {
        pending |= row;
    }
}

static void route_changed(GNetworkMonitor *monitor, GParamSpec *property, gpointer data)
{
    (void)monitor;
    (void)property;
    (void)data;
    pending |= NETWORK;
}

static void watch_connections(void)
{
    route_handler = g_signal_connect(g_network_monitor_get_default(), "notify::network-available",
                                     G_CALLBACK(route_changed), NULL);
    bus = g_bus_get_sync(G_BUS_TYPE_SYSTEM, NULL, NULL);
    if (!bus)
        return;
    for (int i = 0; i < 2; i++) {
        const char *name = i ? BLUEZ : NM;
        gpointer row = GUINT_TO_POINTER(i ? BLUETOOTH : NETWORK);
        subscriptions[i] = g_dbus_connection_signal_subscribe(bus, name, NULL,
            i ? NULL : "PropertiesChanged", NULL, NULL, G_DBUS_SIGNAL_FLAGS_NONE,
            connection_signal, row, NULL);
        subscriptions[i + 2] = g_dbus_connection_signal_subscribe(bus, "org.freedesktop.DBus",
            "org.freedesktop.DBus", "NameOwnerChanged", NULL, name, G_DBUS_SIGNAL_FLAGS_NONE,
            connection_signal, row, NULL);
    }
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

    if (++ticks % 20 == 0) {
        if (sample_system())
            rofi_view_reload();
        if (!events) {
            changed |= UPDATE_VOLUME | UPDATE_MIC;
            subscribe_audio();
        }
        if (!g_getenv("WAYBAR_BACKLIGHT"))
            changed |= UPDATE_BRIGHTNESS;
    }
    if (ticks == 100 && cache_dir) {
        ticks = 0;
        g_autofree char *path = g_build_filename(cache_dir, "network", NULL);
        g_autofree char *row = NULL;
        if (!bus || g_dbus_connection_is_closed(bus))
            pending |= NETWORK | BLUETOOTH;
        else if (g_file_get_contents(path, &row, NULL, NULL) && g_str_has_prefix(row, "Wi-Fi"))
            pending |= NETWORK;
    }
    if (pending && cache_dir && !connections) {
        const char *row = pending == NETWORK ? "network" : pending == BLUETOOTH ? "bluetooth" : "both";
        connections = g_subprocess_new(G_SUBPROCESS_FLAGS_STDOUT_PIPE | G_SUBPROCESS_FLAGS_STDERR_SILENCE,
                                       NULL, "sh", script_path, "--connections", cache_dir, row, NULL);
        pending = 0;
        if (connections)
            g_subprocess_communicate_utf8_async(connections, NULL, NULL, connections_ready, NULL);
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
    if (route_handler) {
        g_signal_handler_disconnect(g_network_monitor_get_default(), route_handler);
        route_handler = 0;
    }
    if (bus) {
        for (guint i = 0; i < G_N_ELEMENTS(subscriptions); i++)
            g_dbus_connection_signal_unsubscribe(bus, subscriptions[i]);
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

    event_lines = g_string_new(NULL);
    subscribe_audio();
    pending = 0;
    watch_connections();
    last_total = last_busy = 0;
    usage[0] = 0;
    sample_system();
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
