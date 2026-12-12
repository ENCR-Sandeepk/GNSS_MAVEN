#!/bin/bash
# =====================================================================
#  undo_feature3.sh  --  remove internet-priority feature
#      sudo bash undo_feature3.sh      (then: sudo reboot)
#  Restores the original wifi_connect and removes the new network files.
#  (The UI / server.c are reverted by deploying the previous versions.)
# =====================================================================
if [ "$(id -u)" != "0" ]; then echo "Please run with sudo"; exit 1; fi
APP=/home/debian/wifi_setup/wifi_connect

# stop the service first: a running binary cannot be overwritten ("Text file busy")
systemctl stop gnss-wifi-connect 2>/dev/null
if [ -f "$APP.orig" ]; then
    if cp --remove-destination -p "$APP.orig" "$APP"; then
        echo "Original wifi_connect restored."
    else
        echo "ERROR: could not restore $APP from $APP.orig"
    fi
else
    echo "No $APP.orig - binary left as is."
fi
nmcli con delete gnss-internet >/dev/null 2>&1 && echo "Removed NetworkManager profile gnss-internet."
rm -f /etc/systemd/network/05-gnss-wlan0.network \
      /etc/systemd/network/25-gnss-usb-ethernet.network \
      /etc/NetworkManager/conf.d/zz-gnss-internet.conf \
      /etc/sysctl.d/90-gnss-linkdown.conf \
      /etc/systemd/system/gnss-wifi-connect.service.d/gnss-hotspot.conf
rmdir /etc/systemd/system/gnss-wifi-connect.service.d 2>/dev/null
systemctl daemon-reload
systemctl start hostapd 2>/dev/null
echo "Feature 3 removed. Reboot to apply:   sudo reboot"
