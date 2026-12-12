/*
 * wifi_setup.c  (extended version of the original by the previous developer)
 * -------------------------------------------------------------------------
 * Sets the Wi-Fi hotspot (hostapd on ap0) name and password.
 *
 *   Name (SSID) : the device serial number; "GNSS" if no serial is set
 *                 (was "GNSS-Device-Unconfigured").
 *   Password    : from ./gnss/config/hotspot.txt  (line: password=...),
 *                 saved by the web UI. If that file does not exist, the
 *                 current password in hostapd.conf is left unchanged.
 *
 * Runs as root with WorkingDirectory=/home/debian:
 *   - at boot, by the ORIGINAL gnss-wifi-setup.service (before hostapd), and
 *   - when the UI saves a password or the serial number changes, by the NEW
 *     hotspot-apply.path/.service (which then restarts hostapd).
 *
 * Usage:
 *   sudo ./wifi_setup            apply
 *   sudo ./wifi_setup --dry-run  show what WOULD change, change nothing
 *
 * Build (on BeaglePlay):  gcc wifi_setup.c serial_reader.c -o wifi_setup
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <ctype.h>
#include <unistd.h>
#include <sys/stat.h>
#include "serial_reader.h"

#define HOSTAPD_CONF      "/etc/hostapd/hostapd.conf"
#define HOSTAPD_CONF_TMP  "/etc/hostapd/hostapd.conf.tmp"
#define HOTSPOT_FILE      "./gnss/config/hotspot.txt"
#define DEFAULT_SSID      "GNSS"
#define DEFAULT_PASS      "gnss1234"          /* only used if hostapd.conf is missing entirely */
#define MAX_SSID_LEN      32                  /* 802.11 limit */
#define MAX_LINE          512

static int dry_run = 0;

static void trim(char *s)
{
    char *p = s;
    while (*p && isspace((unsigned char)*p)) p++;
    if (p != s) memmove(s, p, strlen(p) + 1);
    int len = (int)strlen(s);
    while (len > 0 && isspace((unsigned char)s[len - 1])) s[--len] = '\0';
}

/* Keep printable ASCII only (no newlines can reach hostapd.conf), cap at 32 bytes. */
static void sanitize_ssid(const char *in, char *out, size_t out_size)
{
    size_t j = 0;
    for (size_t i = 0; in[i] && j + 1 < out_size && j < MAX_SSID_LEN; i++) {
        unsigned char c = (unsigned char)in[i];
        if (c >= 0x20 && c <= 0x7E) out[j++] = (char)c;
    }
    out[j] = '\0';
    trim(out);
}

/* WPA2 passphrase: 8..63 printable ASCII characters. */
static int valid_passphrase(const char *p)
{
    size_t n = strlen(p);
    if (n < 8 || n > 63) return 0;
    for (size_t i = 0; i < n; i++) {
        unsigned char c = (unsigned char)p[i];
        if (c < 0x20 || c > 0x7E) return 0;
    }
    return 1;
}

/* Returns 1 and fills pass if hotspot.txt holds a valid password=..., else 0. */
static int read_hotspot_password(char *pass, size_t size)
{
    char line[160];
    FILE *fp = fopen(HOTSPOT_FILE, "r");
    if (!fp) return 0;
    int found = 0;
    while (fgets(line, sizeof(line), fp)) {
        line[strcspn(line, "\r\n")] = '\0';
        if (strncmp(line, "password=", 9) == 0) {
            if (valid_passphrase(line + 9)) {
                snprintf(pass, size, "%s", line + 9);
                found = 1;
            } else {
                printf("[wifi_setup] WARNING: password in %s is not 8-63 printable characters - ignored.\n", HOTSPOT_FILE);
            }
        }
    }
    fclose(fp);
    return found;
}

static int create_default_conf(const char *ssid, const char *pass)
{
    printf("[wifi_setup] %s not found, creating it...\n", HOSTAPD_CONF);
    if (dry_run) return 0;
    system("mkdir -p /etc/hostapd");
    FILE *fout = fopen(HOSTAPD_CONF, "w");
    if (!fout) {
        fprintf(stderr, "ERROR: Cannot create %s\n", HOSTAPD_CONF);
        return -1;
    }
    /* same layout as the hostapd.conf currently used on the boards (interface ap0) */
    fprintf(fout, "ctrl_interface=/var/run/hostapd\nctrl_interface_group=0\n");
    fprintf(fout, "interface=ap0\ndriver=nl80211\n");
    fprintf(fout, "ssid=%s\n", ssid);
    fprintf(fout, "hw_mode=g\nchannel=6\nwmm_enabled=0\nauth_algs=1\nignore_broadcast_ssid=0\n");
    fprintf(fout, "wpa=2\nwpa_passphrase=%s\nwpa_key_mgmt=WPA-PSK\nrsn_pairwise=CCMP\n", pass);
    fclose(fout);
    return 0;
}

/*
 * Update ssid= (always) and wpa_passphrase= (only when new_pass != NULL).
 * Other lines are copied unchanged. The file is rewritten only if something changes.
 */
static int update_hostapd(const char *new_ssid, const char *new_pass)
{
    FILE *fin = fopen(HOSTAPD_CONF, "r");
    if (!fin)
        return create_default_conf(new_ssid, new_pass ? new_pass : DEFAULT_PASS);

    char out[8192];
    size_t olen = 0;
    char line[MAX_LINE];
    int ssid_found = 0, pass_found = 0, changed = 0;
    out[0] = '\0';

    while (fgets(line, sizeof(line), fin)) {
        char repl[MAX_LINE];
        const char *w = line;
        if (strncmp(line, "ssid=", 5) == 0) {
            ssid_found = 1;
            snprintf(repl, sizeof(repl), "ssid=%s\n", new_ssid);
            if (strcmp(repl, line) != 0) {
                changed = 1;
                printf("[wifi_setup] SSID: '%.*s' -> '%s'\n", (int)strcspn(line + 5, "\r\n"), line + 5, new_ssid);
            }
            w = repl;
        } else if (new_pass && strncmp(line, "wpa_passphrase=", 15) == 0) {
            pass_found = 1;
            snprintf(repl, sizeof(repl), "wpa_passphrase=%s\n", new_pass);
            if (strcmp(repl, line) != 0) {
                changed = 1;
                printf("[wifi_setup] Password: changed (from the web UI)\n");
            }
            w = repl;
        }
        size_t n = strlen(w);
        if (olen + n + 1 >= sizeof(out)) {
            fclose(fin);
            fprintf(stderr, "ERROR: %s too large\n", HOSTAPD_CONF);
            return -1;
        }
        memcpy(out + olen, w, n + 1);
        olen += n;
    }
    fclose(fin);

    if (!ssid_found) {
        olen += (size_t)snprintf(out + olen, sizeof(out) - olen, "ssid=%s\n", new_ssid);
        changed = 1;
    }
    if (new_pass && !pass_found) {
        olen += (size_t)snprintf(out + olen, sizeof(out) - olen, "wpa_passphrase=%s\n", new_pass);
        changed = 1;
    }

    if (!changed) {
        printf("[wifi_setup] hostapd.conf already up to date.\n");
        return 0;
    }
    if (dry_run) {
        printf("[wifi_setup] DRY-RUN: would rewrite %s\n", HOSTAPD_CONF);
        return 0;
    }

    FILE *fout = fopen(HOSTAPD_CONF_TMP, "w");
    if (!fout) {
        fprintf(stderr, "ERROR: Cannot create %s\n", HOSTAPD_CONF_TMP);
        return -1;
    }
    fchmod(fileno(fout), 0644);   /* as before: the web UI (user debian) reads the SSID from it */
    int werr = (fputs(out, fout) == EOF);
    werr |= (fflush(fout) != 0);
    werr |= (fsync(fileno(fout)) != 0);
    werr |= (fclose(fout) != 0);
    if (werr) {                                          /* e.g. disk full: keep the old file */
        fprintf(stderr, "ERROR: Cannot write %s - hostapd.conf left unchanged\n", HOSTAPD_CONF_TMP);
        unlink(HOSTAPD_CONF_TMP);
        return -1;
    }
    if (rename(HOSTAPD_CONF_TMP, HOSTAPD_CONF) != 0) {
        perror("ERROR: Failed to replace hostapd.conf");
        return -1;
    }
    return 0;
}

int main(int argc, char **argv)
{
    char serial[64];
    char ssid[64];
    char pass[80];

    if (argc > 1 && strcmp(argv[1], "--dry-run") == 0) {
        dry_run = 1;
        printf("*** DRY-RUN: nothing will be changed ***\n");
    }

    printf("[wifi_setup] Reading device serial number...\n");
    int result = read_device_serial(serial, sizeof(serial));

    if (result == 1) {
        sanitize_ssid(serial, ssid, sizeof(ssid));
        if (ssid[0] == '\0') snprintf(ssid, sizeof(ssid), "%s", DEFAULT_SSID);
        printf("[wifi_setup] Serial found: %s\n", serial);
    } else {
        snprintf(ssid, sizeof(ssid), "%s", DEFAULT_SSID);
        printf("[wifi_setup] %s Using default SSID.\n",
               result == -1 ? "ERROR: Serial file tampered!" : "Serial number not programmed.");
    }

    int have_pass = read_hotspot_password(pass, sizeof(pass));
    if (!have_pass)
        printf("[wifi_setup] No hotspot password saved from the UI - keeping the current password.\n");

    printf("[wifi_setup] Hotspot name (SSID): %s\n", ssid);
    if (update_hostapd(ssid, have_pass ? pass : NULL) != 0) {
        fprintf(stderr, "[wifi_setup] FAILED to update hostapd.conf\n");
        return 1;
    }
    printf("[wifi_setup] Done.\n");
    return 0;
}
