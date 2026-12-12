#!/bin/bash
# =====================================================================
#  install_feature2.sh  --  Wi-Fi hotspot name (serial / GNSS) + password from UI
#
#  Run on the board from the folder containing these files:
#      sudo bash install_feature2.sh
#
#  What it does (and ONLY this):
#    1. Backs up (once):
#         /home/debian/wifi_setup/wifi_setup -> wifi_setup.orig
#         /etc/hostapd/hostapd.conf          -> hostapd.conf.orig
#    2. Builds the extended wifi_setup and checks it with --dry-run
#    3. Installs it, plus the NEW hotspot-apply.path/.service
#  It does NOT restart the hotspot. The new name is used from the next
#  boot, the next password save, or:  sudo systemctl start hotspot-apply
#  Undo with:  sudo bash undo_feature2.sh
# =====================================================================
set -e
cd "$(dirname "$0")"
HERE="$(pwd)"
APP=/home/debian/wifi_setup/wifi_setup

if [ "$(id -u)" != "0" ]; then echo "Please run with sudo"; exit 1; fi

echo "[1/5] Backups..."
if [ ! -f "$APP.orig" ]; then cp -p "$APP" "$APP.orig"; echo "      saved $APP.orig"; else echo "      $APP.orig already exists (kept)"; fi
if [ ! -f /etc/hostapd/hostapd.conf.orig ]; then cp -p /etc/hostapd/hostapd.conf /etc/hostapd/hostapd.conf.orig; echo "      saved /etc/hostapd/hostapd.conf.orig"; else echo "      hostapd.conf.orig already exists (kept)"; fi

echo "[2/5] Build extended wifi_setup..."
gcc -Wall -O2 wifi_setup.c serial_reader.c -o wifi_setup.new
echo "      built wifi_setup.new"

echo "[3/5] Dry-run with the board's current serial/settings (changes nothing)..."
( cd /home/debian && "$HERE/wifi_setup.new" --dry-run ) || { echo "Dry-run reported a problem - NOT installing."; rm -f wifi_setup.new; exit 1; }

echo "[4/5] Install binary..."
# owned by root: it runs as root, so user debian must not be able to replace it
install -m 755 -o root -g root wifi_setup.new "$APP"
rm -f wifi_setup.new

echo "[5/5] Install apply-on-save units..."
install -m 644 hotspot-apply.service /etc/systemd/system/hotspot-apply.service
install -m 644 hotspot-apply.path    /etc/systemd/system/hotspot-apply.path
systemctl daemon-reload
systemctl enable --now hotspot-apply.path

echo
echo "Installed. The hotspot was NOT restarted (current name/password unchanged for now)."
echo "Apply the new name now with:   sudo systemctl start hotspot-apply"
echo "Watch it with:                 journalctl -fu hotspot-apply"
