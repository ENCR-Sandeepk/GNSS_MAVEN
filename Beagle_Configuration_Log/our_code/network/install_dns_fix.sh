#!/bin/bash
# =====================================================================
#  install_dns_fix.sh  --  fix "Temporary failure in name resolution"
#      sudo bash install_dns_fix.sh      (then: sudo reboot)
#
#  Cause: /etc/resolv.conf = "nameserver 127.0.0.1" (dnsmasq, which also
#  gives IPs to hotspot clients), but dnsmasq has NO upstream DNS server
#  since Feature 3 set NetworkManager dns=none.
#
#  What it does (dnsmasq / hotspot / Feature 3 are NOT changed):
#    1. NEW file /etc/dnsmasq.d/gnss-dns.conf : server=8.8.8.8, server=1.1.1.1
#       -> dnsmasq always has real DNS servers (any internet path).
#    2. Backs up /etc/resolvconf.conf -> /etc/resolvconf.conf.gnss-orig (once)
#       and appends  name_servers_append="8.8.8.8 1.1.1.1"
#       -> if dnsmasq ever fails at boot, the board still falls back to 8.8.8.8.
#  Undo with:  sudo bash undo_dns_fix.sh   (then reboot)
# =====================================================================
set -e
if [ "$(id -u)" != "0" ]; then echo "Please run with sudo"; exit 1; fi

DNSF=/etc/dnsmasq.d/gnss-dns.conf
RC=/etc/resolvconf.conf

[ -d /etc/dnsmasq.d ] || { echo "ERROR: /etc/dnsmasq.d missing - nothing changed"; exit 1; }
[ -f "$RC" ] || { echo "ERROR: $RC missing - nothing changed"; exit 1; }

echo "[1/3] dnsmasq upstream servers -> $DNSF"
cat > "$DNSF" <<'EOF'
# GNSS: upstream DNS for dnsmasq (installed by install_dns_fix.sh)
server=8.8.8.8
server=1.1.1.1
EOF
chmod 644 "$DNSF"

echo "[2/3] check dnsmasq config syntax..."
if ! dnsmasq --test -7 /etc/dnsmasq.d,.dpkg-dist,.dpkg-old,.dpkg-new >/dev/null 2>&1; then
    rm -f "$DNSF"
    echo "ERROR: dnsmasq --test failed - file removed, nothing changed"; exit 1
fi
echo "      OK"

echo "[3/3] resolv.conf fallback in $RC"
if grep -q "GNSS-DNS-FIX" "$RC"; then
    echo "      already present (kept)"
else
    [ -f "$RC.gnss-orig" ] || cp -p "$RC" "$RC.gnss-orig"
    printf '\n# GNSS-DNS-FIX (undo_dns_fix.sh restores %s.gnss-orig)\nname_servers_append="8.8.8.8 1.1.1.1"\n' "$RC" >> "$RC"
    echo "      added (backup $RC.gnss-orig)"
fi

echo
echo "Done. Now run:  sudo reboot"
echo "After reboot check:  cat /etc/resolv.conf ; getent hosts google.com"
