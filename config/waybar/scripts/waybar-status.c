#define _GNU_SOURCE

#include <errno.h>
#include <inttypes.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#if __has_include(<systemd/sd-bus.h>)
#include <systemd/sd-bus.h>
#else
/* Public sd-bus ABI used here. NixOS ships libsystemd separately from its headers. */
typedef struct sd_bus sd_bus;
typedef struct sd_bus_message sd_bus_message;
typedef struct sd_bus_slot sd_bus_slot;
typedef struct sd_bus_error sd_bus_error;
typedef int (*sd_bus_message_handler_t)(sd_bus_message *, void *, sd_bus_error *);

int sd_bus_open_user(sd_bus **ret);
sd_bus *sd_bus_unref(sd_bus *bus);
int sd_bus_call_method(sd_bus *bus, const char *destination, const char *path,
                       const char *interface, const char *member, sd_bus_error *error,
                       sd_bus_message **reply, const char *types, ...);
int sd_bus_add_match(sd_bus *bus, sd_bus_slot **slot, const char *match,
                     sd_bus_message_handler_t callback, void *userdata);
int sd_bus_get_property_trivial(sd_bus *bus, const char *destination, const char *path,
                                const char *interface, const char *member, sd_bus_error *error,
                                char type, void *ret);
int sd_bus_process(sd_bus *bus, sd_bus_message **ret);
int sd_bus_wait(sd_bus *bus, uint64_t timeout_us);
#endif

#define SYSTEMD "org.freedesktop.systemd1"
#define MANAGER_PATH "/org/freedesktop/systemd1"
#define UNIT_PATH MANAGER_PATH "/unit/sway_2drecord_2eservice"

static bool recording_start_time(sd_bus *bus, uint64_t ticks_per_second, uint64_t *started)
{
    uint32_t pid;
    if (sd_bus_get_property_trivial(bus, SYSTEMD, UNIT_PATH, SYSTEMD ".Service",
                                    "MainPID", NULL, 'u', &pid) < 0 || !pid)
        return false;

    char path[64];
    snprintf(path, sizeof(path), "/proc/%" PRIu32 "/stat", pid);
    FILE *status = fopen(path, "r");
    if (!status)
        return false;
    char stat[4096];
    size_t count = fread(stat, 1, sizeof(stat) - 1, status);
    fclose(status);
    stat[count] = '\0';

    // Fields 3 to 21 follow the parenthesized process name. Field 22 is start time.
    char *field = strrchr(stat, ')');
    if (!field)
        return false;
    ++field;
    for (int i = 3; i < 22; ++i) {
        field += strspn(field, " ");
        field += strcspn(field, " ");
    }
    field += strspn(field, " ");
    char *end;
    uint64_t ticks = strtoull(field, &end, 10);
    if (field == end)
        return false;
    *started = ticks * 1000000 / ticks_per_second;
    return true;
}

static int recording_changed(sd_bus_message *message, void *userdata, sd_bus_error *error)
{
    (void)message;
    (void)error;
    *(bool *)userdata = true;
    return 0;
}

static int watch_recording(sd_bus *bus)
{
    long ticks_per_second = sysconf(_SC_CLK_TCK);
    if (ticks_per_second <= 0)
        return -EINVAL;

    bool dirty = true;
    int result = sd_bus_add_match(bus, NULL, "type='signal',sender='" SYSTEMD "',path='" UNIT_PATH
                                  "',interface='org.freedesktop.DBus.Properties',member='PropertiesChanged'",
                                  recording_changed, &dirty);
    if (result < 0)
        return result;
    result = sd_bus_add_match(bus, NULL, "type='signal',sender='" SYSTEMD "',path='" MANAGER_PATH
                              "',interface='" SYSTEMD ".Manager',arg0='sway-record.service'",
                              recording_changed, &dirty);
    if (result < 0)
        return result;
    result = sd_bus_call_method(bus, SYSTEMD, MANAGER_PATH, SYSTEMD ".Manager", "Subscribe", NULL, NULL, "");
    if (result < 0)
        return result;

    bool active = false;
    bool have_output = false;
    uint64_t started = 0;
    uint64_t previous = 0;
    while (true) {
        do {
            result = sd_bus_process(bus, NULL);
        } while (result > 0);
        if (result < 0)
            return result;
        if (dirty) {
            dirty = false;
            active = recording_start_time(bus, (uint64_t)ticks_per_second, &started);
        }

        uint64_t timeout = UINT64_MAX;
        uint64_t seconds = UINT64_MAX;
        if (active) {
            struct timespec now;
            if (clock_gettime(CLOCK_BOOTTIME, &now) < 0)
                return -errno;
            uint64_t current = (uint64_t)now.tv_sec * 1000000 + (uint64_t)now.tv_nsec / 1000;
            uint64_t elapsed = current > started ? current - started : 0;
            seconds = elapsed / 1000000;
            timeout = 1000000 - elapsed % 1000000;
        }
        if (!have_output || seconds != previous) {
            if (active)
                printf("{\"text\":\"REC %02" PRIu64 ":%02" PRIu64 ":%02" PRIu64 "\"}\n",
                       seconds / 3600, seconds / 60 % 60, seconds % 60);
            else
                puts("{\"text\":\"\"}");
            if (fflush(stdout) == EOF)
                return -EIO;
            previous = seconds;
            have_output = true;
        }
        result = sd_bus_wait(bus, timeout);
        if (result < 0 && result != -EINTR)
            return result;
    }
}

int main(int argc, char **argv)
{
    if (argc == 2 && strcmp(argv[1], "--check") == 0)
        return EXIT_SUCCESS;
    bool recording = argc == 2 && strcmp(argv[1], "recording") == 0;
    if (!recording)
        return EXIT_FAILURE;

    sd_bus *bus = NULL;
    int result = sd_bus_open_user(&bus);
    if (result >= 0) {
        result = watch_recording(bus);
        sd_bus_unref(bus);
    }
    if (result < 0)
        fprintf(stderr, "Waybar %s: %s\n", argv[1], strerror(-result));
    return result < 0 ? EXIT_FAILURE : EXIT_SUCCESS;
}
