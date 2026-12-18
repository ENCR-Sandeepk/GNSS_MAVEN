#!/bin/bash
# undo_ota.sh -- remove the OTA updater.   sudo bash undo_ota.sh
# Installed program files (JAR/UI/server) are left as they are now.
# Keeps /var/lib/gnss-update (backups + log) unless you add: --purge
[ "$(id -u)" = 0 ] || { echo "Please run with sudo"; exit 1; }
systemctl disable --now gnss-updater.timer gnss-updater.service gnss-updater-boot.service gnss-updater-request.path gnss-updater-request.service 2>/dev/null
rm -f /etc/systemd/system/gnss-updater-boot.service /etc/systemd/system/gnss-updater.service /etc/systemd/system/gnss-updater.timer \
      /etc/systemd/system/gnss-updater-request.path /etc/systemd/system/gnss-updater-request.service
rm -rf /run/gnss-update
systemctl daemon-reload
rm -rf /opt/gnss-update /etc/gnss-update
[ "$1" = "--purge" ] && rm -rf /var/lib/gnss-update
echo "OTA updater removed."
