#!/bin/bash
# =====================================================================
#  install_hotspot_fix.sh  --  make the ap0 hotspot start reliably at boot
#      sudo bash install_hotspot_fix.sh      (then reboot)
#
#  Fixes two BeagleBoard-image conflicts that stop the "GNSS" hotspot:
#    1. udev rules 81/82 create "SoftAp0" on the wl18xx chip, which takes
#       the radio -> hostapd on ap0 fails "Device or resource busy".
#       -> rules are MOVED to /etc/udev/rules.d.backup (not deleted).
#    2. NetworkManager + iwd take over ap0 ~1 s after hostapd starts and
#       switch it back to client mode.
#       -> NEW file /etc/NetworkManager/conf.d/zz-gnss-ignore-ap0.conf
#       -> NEW drop-in /etc/systemd/system/iwd.service.d/gnss-ignore-ap0.conf
#  wlan0 stays managed by NetworkManager/iwd (needed for internet via Wi-Fi).
#  No existing file is edited. Undo with:  sudo bash undo_hotspot_fix.sh
# =====================================================================
if [ "$(id -u)" != "0" ]; then echo "Please run with sudo"; exit 1; fi

echo "[1/3] Disable BeagleBoard SoftAp0 udev rules (moved to backup)..."
mkdir -p /etc/udev/rules.d.backup
for f in 81-add-SoftAp0-interface.rules 82-SoftAp0-start-hostpad.rules; do
    if [ -f "/etc/udev/rules.d/$f" ]; then
        mv "/etc/udev/rules.d/$f" /etc/udev/rules.d.backup/
        echo "      moved $f"
    else
        echo "      $f already moved / not present"
    fi
done

echo "[2/3] NetworkManager: leave ap0 (and SoftAp0) unmanaged..."
printf "[keyfile]\nunmanaged-devices=interface-name:SoftAp0;interface-name:ap0\n" \
    > /etc/NetworkManager/conf.d/zz-gnss-ignore-ap0.conf
echo "      wrote /etc/NetworkManager/conf.d/zz-gnss-ignore-ap0.conf"

echo "[3/3] iwd: do not touch ap0..."
mkdir -p /etc/systemd/system/iwd.service.d
printf "[Service]\nExecStart=\nExecStart=/usr/libexec/iwd --nointerfaces ap0\n" \
    > /etc/systemd/system/iwd.service.d/gnss-ignore-ap0.conf
echo "      wrote /etc/systemd/system/iwd.service.d/gnss-ignore-ap0.conf"
systemctl daemon-reload

echo
echo "Done. Reboot to apply:   sudo reboot"
echo "Then check:  sudo iw dev | grep -E \"Interface|type|ssid\"   (ap0 / ssid ... / type AP)"
