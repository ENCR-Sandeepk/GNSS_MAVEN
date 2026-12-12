/*
 * wifi_connect.c  (fixed version of the original by the previous developer)
 * -------------------------------------------------------------------------
 * Internet through Wi-Fi: joins wlan0 to the router / phone hotspot saved
 * from the web UI in ./gnss/config/wifi_setting.txt
 *      wifiSSID=<url-encoded>&wifiPassword=<url-encoded>
 * An empty wifiSSID means "Wi-Fi internet OFF".
 *
 * Fixes compared to the original:
 *   - "nmcli dev wifi connect ... -- ipv4.route-metric 600" is not valid for
 *     this nmcli ("invalid extra argument '--'") so it never connected.
 *     Now a dedicated NetworkManager profile "gnss-internet" is created with
 *     route metric 50, so Wi-Fi is the PREFERRED internet path:
 *         Wi-Fi 50  >  Ethernet 100  >  USB-Ethernet 200  >  modem (1024)
 *     If Wi-Fi is lost, its route disappears and the next path is used.
 *   - No more hard-coded "ip route replace 192.168.10.0/24 dev eth0"
 *     (wrong once the Ethernet IP is changed from the UI).
 *   - nmcli is run with fork/exec (no shell), so an SSID/password containing
 *     quotes or ; cannot run commands as root.
 *   - Retries every 30 s instead of 5 s (less scanning on the radio that
 *     also runs the hotspot).
 *   - The radio cannot find networks while the hotspot runs (verified on the
 *     board), but once connected both work together. If the network is not
 *     found, the hotspot is stopped for ~15 s to connect, then restarted -
 *     right away, then after 5, 10, 20, 40, 60 minutes while the network
 *     stays out of range, and never while a device uses the hotspot.
 *
 * Runs as root from the ORIGINAL gnss-wifi-connect.service
 * (WorkingDirectory=/home/debian).
 *
 * Usage:   sudo ./wifi_connect              run (service mode)
 *          sudo ./wifi_connect --dry-run    show settings + nmcli commands once
 * Build:   gcc -Wall -O2 wifi_connect.c -o wifi_connect
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <signal.h>
#include <sys/wait.h>
#include <time.h>

#define WIFI_SETTINGS_FILE "./gnss/config/wifi_setting.txt"
#define WIFI_INTERFACE     "wlan0"
#define PROFILE            "gnss-internet"
#define ROUTE_METRIC       "50"
#define RETRY_INTERVAL     30
#define PAUSE_INTERVAL     300  /* min seconds between hotspot pauses (see below) */
#define MAX_PAUSE_INTERVAL 3600 /* doubles after each failed pause, up to 1 hour */
#define MAX_SSID           64
#define MAX_PASS           128
#define MAX_LINE           1024

static volatile int keep_running = 1;
static int dry_run = 0;

static void handle_signal(int sig) { (void)sig; keep_running = 0; }

static void url_decode(char *str)
{
    char *src = str, *dst = str;
    while (*src) {
        if (*src == '%' && src[1] && src[2]) {
            char hex[3] = { src[1], src[2], '\0' };
            *dst++ = (char)strtol(hex, NULL, 16);
            src += 3;
        } else if (*src == '+') {
            *dst++ = ' ';
            src++;
        } else {
            *dst++ = *src++;
        }
    }
    *dst = '\0';
}

/* value of key in "k1=v1&k2=v2" (URL-decoded). 1 = key present. */
static int extract_param(const char *data, const char *key, char *value, size_t max_len)
{
    size_t klen = strlen(key);
    const char *p = data;
    while (p && *p) {
        if (strncmp(p, key, klen) == 0 && p[klen] == '=') {
            p += klen + 1;
            size_t n = strcspn(p, "&\r\n");
            if (n >= max_len) n = max_len - 1;
            memcpy(value, p, n);
            value[n] = '\0';
            url_decode(value);
            return 1;
        }
        p = strchr(p, '&');
        if (p) p++;
    }
    value[0] = '\0';
    return 0;
}

static int printable(const char *s)
{
    for (; *s; s++)
        if ((unsigned char)*s < 0x20 || (unsigned char)*s > 0x7E) return 0;
    return 1;
}

/* 1 = valid SSID set, 0 = Wi-Fi internet off / invalid */
static int read_wifi_settings(char *ssid, char *pass)
{
    char buf[MAX_LINE] = {0};
    FILE *f = fopen(WIFI_SETTINGS_FILE, "r");
    if (!f) return 0;
    size_t n = fread(buf, 1, sizeof(buf) - 1, f);
    buf[n] = '\0';
    fclose(f);

    extract_param(buf, "wifiSSID", ssid, MAX_SSID);
    extract_param(buf, "wifiPassword", pass, MAX_PASS);

    size_t sl = strlen(ssid), pl = strlen(pass);
    if (sl == 0) return 0;
    if (sl > 32 || !printable(ssid)) {
        printf("[wifi_connect] Invalid SSID in settings - ignored.\n");
        return 0;
    }
    if (pl != 0 && (pl < 8 || pl > 63 || !printable(pass))) {
        printf("[wifi_connect] Invalid password in settings (must be 8-63 characters) - ignored.\n");
        return 0;
    }
    return 1;
}

/* Run a command without a shell. quiet=1 hides its output. Returns exit code. */
static int run(char *const argv[], int quiet)
{
    if (dry_run) {
        printf("DRY-RUN: would run:");
        for (int i = 0; argv[i]; i++)
            printf(" %s", (i > 0 && strcmp(argv[i - 1], "wifi-sec.psk") == 0) ? "********" : argv[i]);
        printf("\n");
        return 0;
    }
    fflush(stdout);
    pid_t pid = fork();
    if (pid < 0) return -1;
    if (pid == 0) {
        if (quiet) {
            FILE *nul = freopen("/dev/null", "w", stdout);
            (void)nul;
            nul = freopen("/dev/null", "w", stderr);
            (void)nul;
        }
        execvp(argv[0], argv);
        _exit(127);
    }
    int status;
    if (waitpid(pid, &status, 0) < 0) return -1;
    return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}

/* Run a command (no shell) and read the first line of its output. */
static int run_read(char *const argv[], char *out, size_t size)
{
    int fd[2];
    out[0] = '\0';
    if (pipe(fd) != 0) return -1;
    fflush(stdout);
    pid_t pid = fork();
    if (pid < 0) { close(fd[0]); close(fd[1]); return -1; }
    if (pid == 0) {
        dup2(fd[1], 1);
        close(fd[0]); close(fd[1]);
        FILE *nul = freopen("/dev/null", "w", stderr);
        (void)nul;
        execvp(argv[0], argv);
        _exit(127);
    }
    close(fd[1]);
    FILE *fp = fdopen(fd[0], "r");
    if (fp) {
        if (!fgets(out, (int)size, fp)) out[0] = '\0';
        char tmp[256];
        while (fgets(tmp, sizeof(tmp), fp)) { }
        fclose(fp);
    } else {
        close(fd[0]);
    }
    int status;
    waitpid(pid, &status, 0);
    out[strcspn(out, "\r\n")] = '\0';
    return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}

static int profile_active(void)
{
    char line[128];
    char *argv[] = { "nmcli", "-g", "GENERAL.STATE", "con", "show", PROFILE, NULL };
    if (run_read(argv, line, sizeof(line)) != 0) return 0;
    return strcmp(line, "activated") == 0;
}

static void delete_profile(void)
{
    char *argv[] = { "nmcli", "con", "delete", PROFILE, NULL };
    run(argv, 1);
}

static int create_profile(const char *ssid, const char *pass)
{
    delete_profile();
    if (pass[0]) {
        char *argv[] = { "nmcli", "con", "add", "type", "wifi", "ifname", WIFI_INTERFACE,
                         "con-name", PROFILE, "ssid", (char *)ssid,
                         "wifi-sec.key-mgmt", "wpa-psk", "wifi-sec.psk", (char *)pass,
                         "ipv4.method", "auto", "ipv4.route-metric", ROUTE_METRIC,
                         "ipv6.route-metric", ROUTE_METRIC,
                         "connection.autoconnect", "yes", NULL };
        return run(argv, 1);
    } else {
        char *argv[] = { "nmcli", "con", "add", "type", "wifi", "ifname", WIFI_INTERFACE,
                         "con-name", PROFILE, "ssid", (char *)ssid,
                         "ipv4.method", "auto", "ipv4.route-metric", ROUTE_METRIC,
                         "ipv6.route-metric", ROUTE_METRIC,
                         "connection.autoconnect", "yes", NULL };
        return run(argv, 1);
    }
}

static int bring_up(void)
{
    char *argv[] = { "nmcli", "--wait", "40", "con", "up", PROFILE, "ifname", WIFI_INTERFACE, NULL };
    return run(argv, 1);
}

/* 1 = the GNSS hotspot (hostapd) is running */
static int hotspot_running(void)
{
    char *argv[] = { "systemctl", "is-active", "--quiet", "hostapd", NULL };
    return run(argv, 1) == 0;
}

/* 1 = a phone/PC is connected to the GNSS hotspot (do not interrupt it) */
static int hotspot_in_use(void)
{
    char line[128];
    char *argv[] = { "iw", "dev", "ap0", "station", "dump", NULL };
    run_read(argv, line, sizeof(line));
    return line[0] != '\0';
}

/*
 * The wl18xx radio cannot scan properly while the hotspot (ap0) is running,
 * so the router/phone is often "not found". Once connected, both work together.
 * So: stop the hotspot for a short moment, connect, start the hotspot again.
 */
static int bring_up_with_hotspot_pause(void)
{
    char *stop[]  = { "systemctl", "stop",  "hostapd", NULL };
    char *start[] = { "systemctl", "start", "hostapd", NULL };
    char *scan[]  = { "nmcli", "dev", "wifi", "rescan", "ifname", WIFI_INTERFACE, NULL };

    printf("[wifi_connect] Pausing the hotspot briefly to search for the Wi-Fi network...\n");
    run(stop, 1);
    sleep(3);
    run(scan, 1);
    sleep(8);
    int ret = bring_up();
    run(start, 1);
    printf("[wifi_connect] Hotspot restarted.\n");
    return ret;
}

static void bring_down(void)
{
    char *argv[] = { "nmcli", "con", "down", PROFILE, NULL };
    run(argv, 1);
}

int main(int argc, char **argv)
{
    char ssid[MAX_SSID], pass[MAX_PASS];
    char applied_ssid[MAX_SSID] = "", applied_pass[MAX_PASS] = "";
    int was_off = 0, last_fail_logged = 0;
    time_t last_pause = 0;
    int pause_interval = PAUSE_INTERVAL;

    setvbuf(stdout, NULL, _IOLBF, 0);   /* journal: show each log line immediately */
    if (argc > 1 && strcmp(argv[1], "--dry-run") == 0) dry_run = 1;

    signal(SIGTERM, handle_signal);
    signal(SIGINT, handle_signal);

    printf("[wifi_connect] Internet via Wi-Fi (profile '%s', route metric %s, retry %d s)\n",
           PROFILE, ROUTE_METRIC, RETRY_INTERVAL);

    while (keep_running) {
        if (!read_wifi_settings(ssid, pass)) {
            if (dry_run) { printf("[wifi_connect] Wi-Fi internet is OFF (no SSID saved).\n"); return 0; }
            if (!was_off) {
                printf("[wifi_connect] Wi-Fi internet is OFF (no SSID saved in the UI).\n");
                /* always (also right after a restart): the saved profile would autoconnect */
                bring_down();
                delete_profile();
                applied_ssid[0] = applied_pass[0] = '\0';
                was_off = 1;
            }
            sleep(RETRY_INTERVAL);
            continue;
        }
        was_off = 0;

        /* settings changed in the UI (or first run) -> (re)create the profile */
        if (strcmp(ssid, applied_ssid) != 0 || strcmp(pass, applied_pass) != 0) {
            printf("[wifi_connect] Setting up Wi-Fi '%s'...\n", ssid);
            if (create_profile(ssid, pass) != 0) {
                printf("[wifi_connect] ERROR: could not create the Wi-Fi profile.\n");
                sleep(RETRY_INTERVAL);
                continue;
            }
            snprintf(applied_ssid, sizeof(applied_ssid), "%s", ssid);
            snprintf(applied_pass, sizeof(applied_pass), "%s", pass);
            last_fail_logged = 0;
            pause_interval = PAUSE_INTERVAL;
            last_pause = 0;              /* new network: may pause the hotspot right away */
        }

        if (dry_run) { bring_up(); return 0; }

        if (!profile_active()) {
            int ret = bring_up();
            /* not found with the hotspot on: pause it, at most every PAUSE_INTERVAL s,
             * and never while someone is connected to the hotspot */
            if (ret != 0 && time(NULL) - last_pause >= pause_interval
                    && hotspot_running() && !hotspot_in_use()) {
                last_pause = time(NULL);
                ret = bring_up_with_hotspot_pause();
                if (ret != 0 && pause_interval < MAX_PAUSE_INTERVAL) {
                    pause_interval *= 2;     /* network still not there: pause the hotspot less often */
                    if (pause_interval > MAX_PAUSE_INTERVAL) pause_interval = MAX_PAUSE_INTERVAL;
                }
            }
            if (ret == 0) {
                printf("[wifi_connect] Connected to '%s' - internet via Wi-Fi.\n", ssid);
                last_fail_logged = 0;
                pause_interval = PAUSE_INTERVAL;
            } else if (!last_fail_logged) {
                printf("[wifi_connect] Cannot connect to '%s' (out of range or wrong password). "
                       "Retrying every %d s; other internet paths stay in use.\n", ssid, RETRY_INTERVAL);
                last_fail_logged = 1;     /* log once, not every retry */
            }
        }
        sleep(RETRY_INTERVAL);
    }

    printf("[wifi_connect] Service stopped.\n");
    return 0;
}
