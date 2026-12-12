#!/bin/bash
# =====================================================================
#  wifi_diag.sh  --  READ-ONLY Wi-Fi / network diagnostic for BeaglePlay
#
#  This script ONLY READS information. It does not start, stop, enable,
#  disable or edit anything. Safe to run on a working system.
#
#  Run on the board (PuTTY):
#      sudo bash ~/wifi_diag.sh
#  It writes:  ~/wifi_diag_<date>.txt   (copy that file back to the PC)
# =====================================================================

OUT="$HOME/wifi_diag_$(date +%Y%m%d_%H%M%S).txt"
[ -n "$SUDO_USER" ] && OUT="/home/$SUDO_USER/wifi_diag_$(date +%Y%m%d_%H%M%S).txt"

sec() { echo; echo "=================== $1 ==================="; }
run() { echo; echo "\$ $*"; eval "$@" 2>&1; }

{
sec "SYSTEM"
run "date -u"
run "uname -a"
run "cat /etc/os-release | head -5"
run "uptime"

sec "INTERFACES / ADDRESSES / ROUTES"
run "ip -br link"
run "ip -br addr"
run "ip route"
run "iw dev"
run "rfkill list"

sec "WI-FI RADIO CAPABILITIES (can it do hotspot + client at once?)"
run "iw list | grep -A 15 'Supported interface modes'"
run "iw list | grep -A 12 'valid interface combinations'"
run "ls -la /lib/firmware/ti-connectivity 2>/dev/null | head"

sec "WHO MANAGES WHICH INTERFACE"
run "systemctl is-enabled NetworkManager systemd-networkd hostapd dnsmasq gnss-wifi-setup gnss-wifi-connect wpa_supplicant"
run "systemctl is-active  NetworkManager systemd-networkd hostapd dnsmasq gnss-wifi-setup gnss-wifi-connect wpa_supplicant"
run "systemctl list-dependencies --reverse NetworkManager.service --no-pager"
run "nmcli general status"
run "nmcli device status"
run "nmcli -f NAME,UUID,TYPE,DEVICE,AUTOCONNECT con show"
run "networkctl list"

sec "NETWORKMANAGER CONFIG"
run "cat /etc/NetworkManager/NetworkManager.conf"
run "ls -la /etc/NetworkManager/conf.d/ /etc/NetworkManager/system-connections/"
run "for f in /etc/NetworkManager/conf.d/*; do echo \"--- \$f\"; cat \"\$f\"; done"

sec "SYSTEMD-NETWORKD CONFIG (eth0 / eth2 / others)"
run "ls -la /etc/systemd/network/"
run "for f in /etc/systemd/network/*; do echo \"--- \$f\"; cat \"\$f\"; done"

sec "HOSTAPD"
run "cat /etc/hostapd/hostapd.conf | sed 's/^wpa_passphrase=.*/wpa_passphrase=<hidden>/'"
run "cat /etc/default/hostapd 2>/dev/null"
run "systemctl status hostapd --no-pager -l | head -20"
run "journalctl -u hostapd -b --no-pager | tail -40"

sec "DNSMASQ (DHCP for hotspot clients)"
run "grep -v '^\\s*#' /etc/dnsmasq.conf | grep -v '^\\s*\$'"
run "ls -la /etc/dnsmasq.d/ 2>/dev/null"
run "for f in /etc/dnsmasq.d/*; do echo \"--- \$f\"; grep -v '^\\s*#' \"\$f\" | grep -v '^\\s*\$'; done"
run "systemctl status dnsmasq --no-pager -l | head -20"
run "journalctl -u dnsmasq -b --no-pager | tail -40"

sec "GNSS WIFI SERVICES"
run "systemctl cat gnss-wifi-setup gnss-wifi-connect --no-pager"
run "journalctl -u gnss-wifi-setup -b --no-pager | tail -15"
run "journalctl -u gnss-wifi-connect -b --no-pager | tail -15"
run "ls -la /home/debian/gnss/config/ | grep -i wifi"

sec "OTHER SCRIPTS THAT MIGHT CREATE ap0 / TOUCH WI-FI"
run "grep -rlsE 'ap0|SoftAp|interface add|hostapd|wlan0' /etc/systemd/system /usr/local/bin /opt /etc/rc.local /etc/network 2>/dev/null"
run "ls -la /etc/network/interfaces /etc/network/interfaces.d/ 2>/dev/null"
run "cat /etc/network/interfaces 2>/dev/null"

sec "PORTS (is the UI reachable on all interfaces?)"
run "ss -ltnp | grep -E ':8080|:53 |:67 '"
} > "$OUT"

chown "${SUDO_USER:-$USER}" "$OUT" 2>/dev/null
echo "Diagnostic written to: $OUT"
echo "Nothing was changed on this board."
