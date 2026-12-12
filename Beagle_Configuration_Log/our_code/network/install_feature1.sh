#!/bin/bash
# =====================================================================
#  install_feature1.sh  --  Ethernet IP from the web UI
#
#  Run on the board from the folder containing these files:
#      sudo bash install_feature1.sh
#
#  What it does (and ONLY this):
#    1. Backs up /opt/gnss/ip_manager -> /opt/gnss/ip_manager.orig (once)
#    2. Builds the extended ip_manager and checks it with --dry-run
#    3. Installs it, plus the NEW ip-manager-apply.path/.service
#  It does NOT change the current IP, restart anything, or touch the
#  original ip-manager.service. Undo with:  sudo bash undo_feature1.sh
# =====================================================================
set -e
cd "$(dirname "$0")"

if [ "$(id -u)" != "0" ]; then echo "Please run with sudo"; exit 1; fi

echo "[1/5] Backup original ip_manager..."
if [ ! -f /opt/gnss/ip_manager.orig ]; then
    cp -p /opt/gnss/ip_manager /opt/gnss/ip_manager.orig
    echo "      saved /opt/gnss/ip_manager.orig"
else
    echo "      backup already exists (kept)"
fi

echo "[2/5] Build extended ip_manager..."
gcc -Wall -O2 ip_manager.c -o ip_manager.new
echo "      built ip_manager.new"

echo "[3/5] Dry-run against the CURRENT settings (changes nothing)..."
./ip_manager.new --dry-run || { echo "Dry-run reported a problem - NOT installing."; rm -f ip_manager.new; exit 1; }

echo "[4/5] Install binary..."
install -m 755 -o root -g root ip_manager.new /opt/gnss/ip_manager
rm -f ip_manager.new

echo "[5/5] Install apply-on-save units..."
install -m 644 ip-manager-apply.service /etc/systemd/system/ip-manager-apply.service
install -m 644 ip-manager-apply.path    /etc/systemd/system/ip-manager-apply.path
systemctl daemon-reload
systemctl enable --now ip-manager-apply.path

echo
echo "Installed. Current state was NOT changed."
echo "Saving 'Ethernet Settings' in the UI now applies the IP immediately."
echo "Watch it with:  journalctl -fu ip-manager-apply"
systemctl status ip-manager-apply.path --no-pager | head -5
