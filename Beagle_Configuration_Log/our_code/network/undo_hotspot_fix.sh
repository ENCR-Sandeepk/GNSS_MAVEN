#!/bin/bash
# =====================================================================
#  undo_hotspot_fix.sh  --  restore the original BeagleBoard behaviour
#      sudo bash undo_hotspot_fix.sh      (then reboot)
# =====================================================================
if [ "$(id -u)" != "0" ]; then echo "Please run with sudo"; exit 1; fi
if [ -f /etc/NetworkManager/conf.d/zz-gnss-internet.conf ]; then
    echo "Feature 3 is installed and also keeps ap0 unmanaged. Run  sudo bash undo_feature3.sh  first."
    exit 1
fi

for f in 81-add-SoftAp0-interface.rules 82-SoftAp0-start-hostpad.rules; do
    if [ -f "/etc/udev/rules.d.backup/$f" ]; then
        mv "/etc/udev/rules.d.backup/$f" /etc/udev/rules.d/
        echo "restored $f"
    fi
done
rm -f /etc/NetworkManager/conf.d/zz-gnss-ignore-ap0.conf
rm -f /etc/systemd/system/iwd.service.d/gnss-ignore-ap0.conf
systemctl daemon-reload
echo "Hotspot fix removed. Reboot to apply:   sudo reboot"
