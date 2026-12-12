/*
 * ip_manager.c  (extended version of the original by the previous developer)
 * -------------------------------------------------------------------------
 * Applies the Ethernet (eth0) settings saved from the web UI.
 *
 * Runs as root:
 *   - at boot, by the ORIGINAL ip-manager.service (unchanged), and
 *   - whenever the UI saves new settings, by the NEW ip-manager-apply.path/.service.
 *
 * Input: /home/debian/gnss/config/ip_setting.txt
 *     line 1 : IP:PORT                 (same as the original format, e.g. 192.168.10.100:2000)
 *     netmask=255.255.255.0            (optional, default /24  -> same as original)
 *     gateway=192.168.10.1             (optional, blank = no default route via eth0)
 *     dns=8.8.8.8                      (optional)
 *   A file with only line 1 behaves exactly like the original program.
 *
 * What it does (same as the original, plus mask/gateway/dns):
 *   1. Validates every value (digits and dots only) -> nothing reaches the shell unchecked.
 *   2. Removes other extra IPv4 addresses from eth0, but NEVER the fallback 10.10.0.1.
 *   3. Adds the configured IP with the configured mask.
 *   4. Sets / removes the default route via eth0 (metric 100 = preferred over the modem).
 *   5. Sets DNS for eth0 when systemd-resolved is available.
 *   6. Writes ip_port.txt (used by the Java program) and restarts gnss.service.
 *
 * Usage:
 *   sudo ./ip_manager            apply
 *   sudo ./ip_manager --dry-run  print what WOULD be done, change nothing
 *
 * Build (on BeaglePlay):  gcc ip_manager.c -o ip_manager
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <ctype.h>

#define IP_SETTING_FILE "/home/debian/gnss/config/ip_setting.txt"
#define IP_PORT_FILE    "/home/debian/gnss/config/ip_port.txt"

#define NET_IFACE       "eth0"
#define DEFAULT_PREFIX  24
#define BASE_SERVICE    "gnss.service"
#define DEFAULT_IP      "10.10.0.1"          /* permanent fallback address - never removed */
#define GW_METRIC       "100"                /* Ethernet internet preferred over modem (1024) */

static int dry_run = 0;

static void trim(char *s)
{
    char *p = s;
    while (*p && isspace((unsigned char)*p)) p++;
    if (p != s) memmove(s, p, strlen(p) + 1);

    int len = (int)strlen(s);
    while (len > 0 && isspace((unsigned char)s[len - 1])) {
        s[len - 1] = '\0';
        len--;
    }
}

/* Strict dotted-quad IPv4: 4 parts, digits only, 0..255, no leading junk. */
static int parse_ipv4(const char *s, unsigned int *out)
{
    unsigned int parts[4];
    int n = 0;
    const char *p = s;

    if (!s || !*s || strlen(s) > 15) return 0;
    while (n < 4) {
        if (!isdigit((unsigned char)*p)) return 0;
        unsigned int v = 0;
        int digits = 0;
        while (isdigit((unsigned char)*p)) {
            v = v * 10 + (unsigned int)(*p - '0');
            if (++digits > 3 || v > 255) return 0;
            p++;
        }
        parts[n++] = v;
        if (n < 4) {
            if (*p != '.') return 0;
            p++;
        }
    }
    if (*p != '\0') return 0;
    if (out) *out = (parts[0] << 24) | (parts[1] << 16) | (parts[2] << 8) | parts[3];
    return 1;
}

/* Netmask -> prefix length; -1 if not a valid contiguous mask (/8../30). */
static int mask_to_prefix(const char *mask)
{
    unsigned int m;
    if (!parse_ipv4(mask, &m)) return -1;
    int prefix = 0;
    while (prefix < 32 && (m & (0x80000000u >> prefix))) prefix++;
    if (prefix < 32 && (m << prefix) != 0) return -1;          /* holes in the mask */
    if (prefix < 8 || prefix > 30) return -1;
    return prefix;
}

static int read_file_line(const char *path, char *buf, size_t size)
{
    FILE *fp = fopen(path, "r");
    if (!fp) {
        perror(path);
        return -1;
    }
    if (!fgets(buf, (int)size, fp)) {
        fclose(fp);
        return -1;
    }
    fclose(fp);
    trim(buf);
    return 0;
}

/* Read "key=value" lines 2..N of the setting file. Missing keys stay empty. */
static void read_optional_keys(const char *path, char *mask, size_t ms,
                               char *gw, size_t gs, char *dns, size_t ds)
{
    char line[160];
    FILE *fp = fopen(path, "r");
    if (!fp) return;
    if (!fgets(line, sizeof(line), fp)) {       /* skip line 1 (IP:PORT) */
        fclose(fp);
        return;
    }
    while (fgets(line, sizeof(line), fp)) {
        trim(line);
        char *eq = strchr(line, '=');
        if (!eq) continue;
        *eq = '\0';
        char *key = line, *val = eq + 1;
        trim(key);
        trim(val);
        if (strcmp(key, "netmask") == 0) snprintf(mask, ms, "%s", val);
        else if (strcmp(key, "gateway") == 0) snprintf(gw, gs, "%s", val);
        else if (strcmp(key, "dns") == 0) snprintf(dns, ds, "%s", val);
    }
    fclose(fp);
}

static int split_ip_port(const char *input, char *ip, size_t ip_size, char *port, size_t port_size)
{
    const char *colon = strchr(input, ':');
    if (!colon) return -1;

    size_t ip_len = (size_t)(colon - input);
    if (ip_len == 0 || ip_len >= ip_size) return -1;

    strncpy(ip, input, ip_len);
    ip[ip_len] = '\0';

    strncpy(port, colon + 1, port_size - 1);
    port[port_size - 1] = '\0';

    trim(ip);
    trim(port);

    if (strlen(ip) == 0 || strlen(port) == 0) return -1;
    for (const char *c = port; *c; c++)
        if (!isdigit((unsigned char)*c)) return -1;      /* port: digits only */
    if (atoi(port) < 1 || atoi(port) > 65535) return -1;
    return 0;
}

static int write_ip_port_file(const char *path, const char *ip, const char *port)
{
    if (dry_run) {
        printf("DRY-RUN: would write %s -> %s:%s\n", path, ip, port);
        return 0;
    }
    FILE *fp = fopen(path, "w");
    if (!fp) {
        perror(path);
        return -1;
    }
    fprintf(fp, "%s:%s\n", ip, port);
    fclose(fp);
    return 0;
}

static int run_cmd(const char *cmd)
{
    if (dry_run) {
        printf("DRY-RUN: would run: %s\n", cmd);
        return 0;
    }
    printf("RUN: %s\n", cmd);
    int ret = system(cmd);
    if (ret != 0)
        printf("Command failed with code %d\n", ret);
    return ret;
}

/*
 * Remove extra IPv4 addresses from eth0, keeping:
 *   - DEFAULT_IP (10.10.0.1)  - the permanent fallback
 *   - target_ip with the target prefix (if it is already correct)
 * Uses each address's REAL prefix when deleting (the original assumed /24).
 */
static void delete_old_additional_ips(const char *iface, const char *target_ip, int target_prefix)
{
    char cmd[512];
    char line[256];
    FILE *fp;

    snprintf(cmd, sizeof(cmd), "ip -o -4 addr show dev %s | awk '{print $4}'", iface);
    fp = popen(cmd, "r");
    if (!fp) {
        printf("Failed to read existing IPs\n");
        return;
    }

    while (fgets(line, sizeof(line), fp)) {
        trim(line);                                   /* e.g. "192.168.10.100/24" */
        if (strlen(line) == 0) continue;

        char addr[64];
        int prefix = 0;
        char *slash = strchr(line, '/');
        if (!slash) continue;
        *slash = '\0';
        snprintf(addr, sizeof(addr), "%.63s", line);   /* IPv4 text is at most 15 chars */
        prefix = atoi(slash + 1);
        if (!parse_ipv4(addr, NULL) || prefix < 1 || prefix > 32) continue;   /* never pass junk to shell */

        if (strcmp(addr, DEFAULT_IP) == 0) continue;                         /* keep fallback */
        if (strcmp(addr, target_ip) == 0 && prefix == target_prefix) continue; /* already correct */

        snprintf(cmd, sizeof(cmd), "ip addr del %s/%d dev %s 2>/dev/null", addr, prefix, iface);
        run_cmd(cmd);
    }
    pclose(fp);
}

static int address_present(const char *iface, const char *ip, int prefix)
{
    char cmd[256];
    char want[64];
    char line[128];
    int found = 0;

    snprintf(want, sizeof(want), "%s/%d", ip, prefix);
    snprintf(cmd, sizeof(cmd), "ip -o -4 addr show dev %s | awk '{print $4}'", iface);
    FILE *fp = popen(cmd, "r");
    if (!fp) return 0;
    while (fgets(line, sizeof(line), fp)) {
        trim(line);
        if (strcmp(line, want) == 0) found = 1;
    }
    pclose(fp);
    return found;
}

int main(int argc, char **argv)
{
    char setting_line[128] = {0};
    char current_line[128] = {0};
    char setting_ip[64] = {0};
    char setting_port[32] = {0};
    char mask[64] = {0}, gateway[64] = {0}, dns[64] = {0};
    char cmd[256];
    unsigned int ip_u = 0, gw_u = 0;

    if (argc > 1 && strcmp(argv[1], "--dry-run") == 0) {
        dry_run = 1;
        printf("*** DRY-RUN: nothing will be changed ***\n");
    }

    if (read_file_line(IP_SETTING_FILE, setting_line, sizeof(setting_line)) != 0) {
        printf("Failed to read %s\n", IP_SETTING_FILE);
        return 1;
    }
    if (split_ip_port(setting_line, setting_ip, sizeof(setting_ip), setting_port, sizeof(setting_port)) != 0) {
        printf("Invalid format in %s. Expected: IP:PORT\n", IP_SETTING_FILE);
        return 1;
    }
    if (!parse_ipv4(setting_ip, &ip_u)) {
        printf("Invalid IP address '%s' - nothing changed.\n", setting_ip);
        return 1;
    }
    /* reject addresses that can never be a host address */
    if ((ip_u >> 24) == 0 || (ip_u >> 24) == 127 || (ip_u >> 24) >= 224) {
        printf("IP address '%s' is not usable - nothing changed.\n", setting_ip);
        return 1;
    }
    /* hotspot subnet 192.168.50.0/24 belongs to ap0 */
    if ((ip_u & 0xFFFFFF00u) == 0xC0A83200u) {
        printf("IP address '%s' is in the Wi-Fi hotspot range 192.168.50.x - nothing changed.\n", setting_ip);
        return 1;
    }

    read_optional_keys(IP_SETTING_FILE, mask, sizeof(mask), gateway, sizeof(gateway), dns, sizeof(dns));

    int prefix = DEFAULT_PREFIX;                      /* no netmask line -> /24, exactly as before */
    if (strlen(mask) > 0) {
        prefix = mask_to_prefix(mask);
        if (prefix < 0) {
            printf("Invalid subnet mask '%s' - nothing changed.\n", mask);
            return 1;
        }
    }
    unsigned int netmask_u = (prefix == 0) ? 0 : (0xFFFFFFFFu << (32 - prefix));
    unsigned int host = ip_u & ~netmask_u;
    if (host == 0 || host == (~netmask_u)) {
        printf("IP '%s/%d' is a network/broadcast address - nothing changed.\n", setting_ip, prefix);
        return 1;
    }

    int use_gw = 0;
    if (strlen(gateway) > 0) {
        if (!parse_ipv4(gateway, &gw_u)) {
            printf("Invalid gateway '%s' - nothing changed.\n", gateway);
            return 1;
        }
        if ((gw_u & netmask_u) != (ip_u & netmask_u) || gw_u == ip_u) {
            printf("Gateway '%s' is not in the same subnet as %s/%d - nothing changed.\n", gateway, setting_ip, prefix);
            return 1;
        }
        use_gw = 1;
    }
    /* the whole subnet must not overlap the hotspot 192.168.50.0/24 (e.g. 192.168.1.5/16) */
    if (prefix <= 24 && (0xC0A83200u & netmask_u) == (ip_u & netmask_u)) {
        printf("Subnet %s/%d overlaps the Wi-Fi hotspot range 192.168.50.x - nothing changed.\n", setting_ip, prefix);
        return 1;
    }
    int use_dns = 0;
    if (strlen(dns) > 0) {
        if (!parse_ipv4(dns, NULL)) {
            printf("Invalid DNS '%s' - nothing changed.\n", dns);
            return 1;
        }
        use_dns = 1;
    }

    if (read_file_line(IP_PORT_FILE, current_line, sizeof(current_line)) != 0)
        current_line[0] = '\0';

    printf("Configured  : %s:%s  /%d  gw=%s  dns=%s\n", setting_ip, setting_port, prefix,
           use_gw ? gateway : "(none)", use_dns ? dns : "(none)");
    printf("Stored file : %s\n", strlen(current_line) ? current_line : "(empty)");
    printf("Default IP  : %s (always kept)\n", DEFAULT_IP);

    /* 1. add the configured IP FIRST (unless it is the fallback itself, or already present).
     *    If that fails, stop here: the old IP stays and nothing else is changed. */
    if (strcmp(setting_ip, DEFAULT_IP) == 0) {
        printf("Configured IP is default IP, no additional IP add needed.\n");
    } else if (!dry_run && address_present(NET_IFACE, setting_ip, prefix)) {
        printf("%s/%d already on %s.\n", setting_ip, prefix, NET_IFACE);
    } else {
        snprintf(cmd, sizeof(cmd), "ip addr add %s/%d dev %s", setting_ip, prefix, NET_IFACE);
        if (run_cmd(cmd) != 0 && !(!dry_run && address_present(NET_IFACE, setting_ip, prefix))) {
            printf("Could not add %s/%d - old IP kept, nothing else changed.\n", setting_ip, prefix);
            return 1;
        }
    }

    /* 2. then remove other extra IPs (never the fallback, never the new one) */
    delete_old_additional_ips(NET_IFACE, setting_ip, prefix);
    /* deleting an old PRIMARY address in the same subnet can also remove the new (secondary)
     * one when promote_secondaries is off -> make sure it is still there */
    if (!dry_run && strcmp(setting_ip, DEFAULT_IP) != 0 && !address_present(NET_IFACE, setting_ip, prefix)) {
        snprintf(cmd, sizeof(cmd), "ip addr add %s/%d dev %s", setting_ip, prefix, NET_IFACE);
        run_cmd(cmd);
    }

    /* 3. default route via eth0: set when a gateway is given, removed when blank */
    if (use_gw) {
        snprintf(cmd, sizeof(cmd), "ip route replace default via %s dev %s metric %s", gateway, NET_IFACE, GW_METRIC);
        run_cmd(cmd);
    } else {
        /* usually there is no such route (no gateway was set) - that is fine, so never report failure */
        snprintf(cmd, sizeof(cmd), "ip route del default dev %s metric %s 2>/dev/null || true", NET_IFACE, GW_METRIC);
        run_cmd(cmd);
    }

    /* 4. DNS for eth0 (only if systemd-resolved is in use) */
    if (use_dns) {
        snprintf(cmd, sizeof(cmd),
                 "command -v resolvectl >/dev/null 2>&1 && systemctl is-active --quiet systemd-resolved"
                 " && resolvectl dns %s %s || echo 'DNS not applied (systemd-resolved not active)'",
                 NET_IFACE, dns);
        run_cmd(cmd);
    }

    /* 5. ip_port.txt for the Java program, then restart it (same as the original) */
    if (write_ip_port_file(IP_PORT_FILE, setting_ip, setting_port) != 0) {
        printf("Failed to update %s\n", IP_PORT_FILE);
        return 1;
    }
    snprintf(cmd, sizeof(cmd), "systemctl restart %s", BASE_SERVICE);
    run_cmd(cmd);

    printf("IP cleanup and update completed successfully.\n");
    return 0;
}
