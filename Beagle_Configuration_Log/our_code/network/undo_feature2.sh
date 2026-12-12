#!/bin/bash
# =====================================================================
#  undo_feature2.sh  --  remove the hotspot name/password feature
#      sudo bash undo_feature2.sh
#  Restores the original wifi_setup and hostapd.conf, removes the new units,
#  and restarts the hotspot with the original settings.
#  (The UI / server.c are reverted by deploying the previous versions.)
# =====================================================================
if [ "$(id -u)" != "0" ]; then echo "Please run with sudo"; exit 1; fi
APP=/home/debian/wifi_setup/wifi_setup

systemctl disable --now hotspot-apply.path 2>/dev/null
rm -f /etc/systemd/system/hotspot-apply.path /etc/systemd/system/hotspot-apply.service
systemctl daemon-reload

if [ -f "$APP.orig" ]; then cp --remove-destination -p "$APP.orig" "$APP" && echo "Original wifi_setup restored."; else echo "No $APP.orig - binary left as is."; fi
if [ -f /etc/hostapd/hostapd.conf.orig ]; then
    cp -p /etc/hostapd/hostapd.conf.orig /etc/hostapd/hostapd.conf
    echo "Original hostapd.conf restored."
    systemctl restart hostapd && echo "Hotspot restarted with the original settings."
fi
echo "Feature 2 removed. (~/gnss/config/hotspot.txt is left in place; the original program ignores it.)"
