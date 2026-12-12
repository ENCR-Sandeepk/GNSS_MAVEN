#!/bin/bash
# =====================================================================
#  install_feature3.sh  --  internet through Wi-Fi / Ethernet / USB-Ethernet
#      sudo bash install_feature3.sh      (then: sudo reboot)
#
#  Priority (lower route metric wins, automatic fall-back):
#      Wi-Fi 50  >  Ethernet 100  >  USB-Ethernet 200  >  modem eth2 (1024)
#  The modem is NOT touched (20-eth2.network, 10-cdc-ether.link,
#  interfaces.d/eth2 + cellular unchanged): it simply becomes the last choice.
#
#  What it does:
#    1. Backs up /home/debian/wifi_setup/wifi_connect -> wifi_connect.orig (once)
#    2. Builds the fixed wifi_connect and checks it with --dry-run
#    3. Installs it (used by the ORIGINAL gnss-wifi-connect.service)
#    4. Adds NEW files (no existing file is edited):
#         /etc/systemd/network/05-gnss-wlan0.network
#         /etc/systemd/network/25-gnss-usb-ethernet.network
#         /etc/NetworkManager/conf.d/zz-gnss-internet.conf
#         /etc/sysctl.d/90-gnss-linkdown.conf  (unplugged Ethernet -> fall back)
#         /etc/systemd/system/gnss-wifi-connect.service.d/gnss-hotspot.conf
#           (hotspot is always started again when the service stops)
#  Nothing is restarted - reboot to apply.
#  Undo with:  sudo bash undo_feature3.sh   (then reboot)
# =====================================================================
set -e
cd "$(dirname "$0")"
HERE="$(pwd)"
APP=/home/debian/wifi_setup/wifi_connect

if [ "$(id -u)" != "0" ]; then echo "Please run with sudo"; exit 1; fi

if [ ! -f /etc/NetworkManager/conf.d/zz-gnss-ignore-ap0.conf ]; then
    echo "NOTE: hotspot fix not installed yet - run  sudo bash install_hotspot_fix.sh  as well."
fi

echo "[1/4] Backup original wifi_connect..."
if [ ! -f "$APP.orig" ]; then cp -p "$APP" "$APP.orig"; echo "      saved $APP.orig"; else echo "      $APP.orig already exists (kept)"; fi

echo "[2/4] Build fixed wifi_connect..."
gcc -Wall -O2 wifi_connect.c -o wifi_connect.new
echo "      built wifi_connect.new"

echo "[3/4] Dry-run with the current Wi-Fi settings (changes nothing)..."
( cd /home/debian && "$HERE/wifi_connect.new" --dry-run ) || { echo "Dry-run failed - NOT installing."; rm -f wifi_connect.new; exit 1; }
# owned by root: it runs as root, so user debian must not be able to replace it
install -m 755 -o root -g root wifi_connect.new "$APP"
rm -f wifi_connect.new

echo "[4/4] Install network files (new files only)..."
install -m 644 05-gnss-wlan0.network         /etc/systemd/network/05-gnss-wlan0.network
install -m 644 25-gnss-usb-ethernet.network  /etc/systemd/network/25-gnss-usb-ethernet.network
install -m 644 zz-gnss-internet.conf         /etc/NetworkManager/conf.d/zz-gnss-internet.conf
install -m 644 90-gnss-linkdown.conf         /etc/sysctl.d/90-gnss-linkdown.conf
mkdir -p /etc/systemd/system/gnss-wifi-connect.service.d
install -m 644 gnss-wifi-connect-hotspot.conf /etc/systemd/system/gnss-wifi-connect.service.d/gnss-hotspot.conf
systemctl daemon-reload

echo
echo "Installed. Nothing was restarted. Apply with:   sudo reboot"
echo "After reboot: set the Wi-Fi network in the UI ('Internet via Wi-Fi'), then check:"
echo "   ip route | grep default"
echo "   journalctl -u gnss-wifi-connect -n 10 --no-pager"
