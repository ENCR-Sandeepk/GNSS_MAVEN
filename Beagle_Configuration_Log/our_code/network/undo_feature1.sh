#!/bin/bash
# =====================================================================
#  undo_feature1.sh  --  remove the Ethernet-IP-from-UI feature
#      sudo bash undo_feature1.sh
#  Restores the original /opt/gnss/ip_manager and removes the two new units.
#  (The UI / server.c are reverted by deploying the previous versions.)
# =====================================================================
if [ "$(id -u)" != "0" ]; then echo "Please run with sudo"; exit 1; fi

systemctl disable --now ip-manager-apply.path 2>/dev/null
rm -f /etc/systemd/system/ip-manager-apply.path /etc/systemd/system/ip-manager-apply.service
systemctl daemon-reload

if [ -f /opt/gnss/ip_manager.orig ]; then
    cp -p /opt/gnss/ip_manager.orig /opt/gnss/ip_manager
    echo "Original /opt/gnss/ip_manager restored."
else
    echo "No backup found (/opt/gnss/ip_manager.orig) - binary left as is."
fi
echo "Feature 1 removed."
