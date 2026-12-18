#!/bin/bash
# =====================================================================
#  install_ota.sh  --  install the OTA updater (phase 1: manual commands)
#      sudo bash install_ota.sh
#  Needs in this folder: gnss-updater.sh, gnss_serial.c, serial_reader.c/.h,
#                        update_pub.pem (copied from the PC keys/ folder)
#  Asks for the update-FTP password (stored only in /etc/gnss-update/server.conf, mode 600).
#  Adds NEW files only; gnss.service / UI / JAR are NOT changed or restarted.
#  Undo: sudo bash undo_ota.sh
# =====================================================================
set -e
cd "$(dirname "$0")"
[ "$(id -u)" = 0 ] || { echo "Please run with sudo"; exit 1; }
for f in gnss-updater.sh gnss_serial.c serial_reader.c serial_reader.h update_pub.pem; do
    [ -f "$f" ] || { echo "ERROR: $f missing - nothing changed"; exit 1; }
done
openssl pkey -pubin -in update_pub.pem -noout || { echo "ERROR: update_pub.pem is not a public key"; exit 1; }
bash -n gnss-updater.sh

echo "[1/4] build gnss_serial"
gcc -O2 -Wall gnss_serial.c serial_reader.c -o /tmp/gnss_serial

echo "[2/4] install files"
mkdir -p /opt/gnss-update /etc/gnss-update /var/lib/gnss-update
chmod 700 /etc/gnss-update /var/lib/gnss-update
install -m 755 -o root -g root gnss-updater.sh /opt/gnss-update/gnss-updater
install -m 755 -o root -g root /tmp/gnss_serial /etc/gnss-update/gnss_serial
install -m 644 -o root -g root update_pub.pem /etc/gnss-update/update_pub.pem
[ -f /etc/gnss-update/device.conf ] || echo "channel=pilot" > /etc/gnss-update/device.conf

echo "[3/4] update server"
if [ -f /etc/gnss-update/server.conf ]; then
    echo "      server.conf exists (kept)"
else
    read -r -s -p "      Update FTP password for user OTAGNSS: " PW; echo
    [ -n "$PW" ] || { echo "ERROR: empty password"; exit 1; }
    umask 077
    printf 'host=122.15.209.75\nport=50004\nuser=OTAGNSS\npassword=%s\nfolder=/gnss_update\nactive_mode=no\n' "$PW" \
        > /etc/gnss-update/server.conf
    chmod 600 /etc/gnss-update/server.conf
fi

echo "[4/4] boot-recovery service"
cat > /etc/systemd/system/gnss-updater-boot.service <<'EOF'
[Unit]
Description=GNSS OTA updater - boot recovery (rollback after power cut)
After=network-online.target gnss.service gnss_gui_server.service
Wants=network-online.target

[Service]
Type=simple
ExecStart=/opt/gnss-update/gnss-updater boot

[Install]
WantedBy=multi-user.target
EOF
cat > /etc/systemd/system/gnss-updater.service <<'EOF'
[Unit]
Description=GNSS OTA updater - check and install
After=network-online.target gnss.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/opt/gnss-update/gnss-updater update --timer
TimeoutStartSec=5h
Nice=10
EOF
# continuous: every 6 h; burst: every wake-up (each wake is a fresh boot)
cat > /etc/systemd/system/gnss-updater.timer <<'EOF'
[Unit]
Description=GNSS OTA updater - every boot (+2 min) and every 6 h

[Timer]
OnBootSec=2min
OnUnitActiveSec=6h

[Install]
WantedBy=timers.target
EOF
# UI buttons: server.c writes ~/gnss/config/update_request.txt (check|install)
cat > /etc/systemd/system/gnss-updater-request.service <<'EOF'
[Unit]
Description=GNSS OTA updater - request from the web UI

[Service]
Type=oneshot
ExecStart=/opt/gnss-update/gnss-updater request
TimeoutStartSec=1h
EOF
cat > /etc/systemd/system/gnss-updater-request.path <<'EOF'
[Unit]
Description=GNSS OTA updater - watch for web UI requests

[Path]
PathExists=/home/debian/gnss/config/update_request.txt

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable gnss-updater-boot.service
systemctl enable --now gnss-updater.timer
systemctl enable --now gnss-updater-request.path

echo
/opt/gnss-update/gnss-updater status | head -6
echo
echo "Done. Device channel = $(cat /etc/gnss-update/device.conf)"
echo "Test:  sudo /opt/gnss-update/gnss-updater check"
