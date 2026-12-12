#!/bin/bash
# =====================================================================
#  undo_dns_fix.sh  --  remove install_dns_fix.sh changes
#      sudo bash undo_dns_fix.sh      (then: sudo reboot)
# =====================================================================
if [ "$(id -u)" != "0" ]; then echo "Please run with sudo"; exit 1; fi
RC=/etc/resolvconf.conf

rm -f /etc/dnsmasq.d/gnss-dns.conf && echo "removed /etc/dnsmasq.d/gnss-dns.conf"

if [ -f "$RC.gnss-orig" ]; then
    cp -p "$RC.gnss-orig" "$RC" && rm -f "$RC.gnss-orig" && echo "restored $RC"
else
    echo "no $RC.gnss-orig backup - $RC left as is"
fi
echo "Done. Now run:  sudo reboot"
