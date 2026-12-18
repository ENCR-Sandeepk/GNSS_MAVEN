#!/bin/bash
# =====================================================================
#  gnss-updater  --  OTA updater core (phase 1)          runs as root
#
#  gnss-updater check          download + verify + pre-check  -> STAGED
#  gnss-updater install        install the STAGED package (backup,
#                              health check, automatic rollback)
#  gnss-updater update         check, then install if something staged
#  gnss-updater boot           boot recovery (power cut / unconfirmed)
#  gnss-updater status         show state
#
#  Files:  /etc/gnss-update/server.conf   FTP server (root only)
#          /etc/gnss-update/device.conf   channel=stable|pilot
#          /etc/gnss-update/update_pub.pem  public key
#          /var/lib/gnss-update/          state, staging, backups, log
# =====================================================================
umask 022
export LC_ALL=C PATH=/usr/sbin:/usr/bin:/sbin:/bin

UPDATER_VERSION=1
CONF_DIR=/etc/gnss-update
LIB=/var/lib/gnss-update
STAGE=$LIB/staging
BACKUP=$LIB/backup
LOG=$LIB/updater.log
LOCKFILE=/run/gnss-updater.flock
BUSY=/run/gnss-update.lock          # exists while installing (Java holds sleep)
PUBKEY=$CONF_DIR/update_pub.pem

HOME_DIR=/home/debian
JAR_DST=$HOME_DIR/GNSS_Rover_Base.jar
UI_DIR=$HOME_DIR/gnss/ui
UI_INDEX=$HOME_DIR/gnss/index.html
SRV_C=$HOME_DIR/server.c
SRV_BIN=$HOME_DIR/gnss_gui_server

HEALTH_STABLE_SEC=${HEALTH_STABLE_SEC:-120}
# ---------------------------------------------------------------------

log()  { echo "$(date '+%F %T') $*" | tee -a "$LOG"; }
die()  { log "ERROR: $*"; exit 1; }

st_get() { cat "$LIB/$1" 2>/dev/null; }
st_set() { printf '%s\n' "$2" > "$LIB/$1.tmp" && sync "$LIB/$1.tmp" 2>/dev/null; mv -f "$LIB/$1.tmp" "$LIB/$1"; sync; publish_status; }

# public status for the Java app and the UI (no secrets)
STATUS_DIR=/run/gnss-update
publish_status() {   # publish_status [override-state]
    mkdir -p "$STATUS_DIR"; chmod 755 "$STATUS_DIR"
    {
        echo "state=${1:-$(st_get state)}"
        echo "installed_version=$(st_get installed_version)"
        echo "staged_version=$(st_get staged_version)"
        echo "last_check=$(st_get last_check)"
        echo "last_result=$(st_get last_result)"
    } > "$STATUS_DIR/status.tmp" 2>/dev/null && chmod 644 "$STATUS_DIR/status.tmp" \
      && mv -f "$STATUS_DIR/status.tmp" "$STATUS_DIR/status"
}
INSTALL_NOW=/run/gnss-update/install_now   # manual request while an automatic run is waiting
HEARTBEAT=/dev/shm/gnss_heartbeat
SAFE_POINT=/dev/shm/gnss_safe_point
fresh() { [ -f "$1" ] && [ $(( $(date +%s) - $(stat -c %Y "$1") )) -lt "$2" ]; }

conf_get() {  # conf_get file key  (key=value, no shell sourcing)
    grep -m1 "^$2=" "$1" 2>/dev/null | cut -d= -f2- | tr -d '\r'
}

ver_gt() {    # ver_gt a b  -> true if a > b
    [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -1)" = "$1" ]
}

serial() {
    local s
    s=$(cd "$HOME_DIR" && "$CONF_DIR/gnss_serial" 2>/dev/null) || s=""
    s=$(printf '%s' "$s" | tr -cd 'A-Za-z0-9._-')
    [ -n "$s" ] || s="NOSERIAL-$(tr -d ':' < /sys/class/net/eth0/address 2>/dev/null)"
    echo "$s"
}

# ---------------- FTP ------------------------------------------------
NETRC=""
ftp_init() {   # ftp_init [conf-file]
    local c=${1:-$CONF_DIR/server.conf}
    [ -f "$c" ] || die "missing $c"
    FTP_HOST=$(conf_get "$c" host); FTP_PORT=$(conf_get "$c" port)
    FTP_USER=$(conf_get "$c" user); FTP_PASS=$(conf_get "$c" password)
    FTP_DIR=$(conf_get "$c" folder); FTP_ACTIVE=$(conf_get "$c" active_mode)
    [ -n "$FTP_HOST" ] && [ -n "$FTP_USER" ] || die "server.conf incomplete"
    FTP_PORT=${FTP_PORT:-21}; FTP_DIR=${FTP_DIR:-/gnss_update}; FTP_DIR=${FTP_DIR%/}
    [ -n "$NETRC" ] && rm -f "$NETRC"
    NETRC=$(mktemp /run/gnss-upd-netrc.XXXXXX); chmod 600 "$NETRC"
    printf 'machine %s login %s password %s\n' "$FTP_HOST" "$FTP_USER" "$FTP_PASS" > "$NETRC"
}
curl_ftp() {   # common options; password never on command line
    local extra=()
    [ "$FTP_ACTIVE" = "yes" ] && extra=(--ftp-port -)
    curl --silent --show-error --fail --netrc-file "$NETRC" \
         --connect-timeout 20 "${extra[@]}" "$@"
}
ftp_url() { echo "ftp://$FTP_HOST:$FTP_PORT$FTP_DIR/$1"; }
ftp_get() {    # ftp_get remote local [max-seconds]  (resumable, 3 tries)
    local i
    for i in 1 2 3; do
        curl_ftp --max-time "${3:-120}" -C - -o "$2" "$(ftp_url "$1")" && return 0
        sleep 5
    done
    return 1
}
ftp_ok() { curl_ftp --max-time 30 --list-only "$(ftp_url "")" >/dev/null; }

cleanup() { [ -n "$NETRC" ] && rm -f "$NETRC"; rm -f "$BUSY"; [ -n "$HOLDS_LOCK" ] && publish_status; }
trap cleanup EXIT

# ---------------- report ---------------------------------------------
report() {    # report RESULT VERSION DETAIL   (only on events)
    local f name
    name="$(serial)_$(date '+%Y%m%d_%H%M%S').txt"
    f=$(mktemp /run/gnss-upd-rep.XXXXXX)
    {
        echo "serial=$(serial)"; echo "time=$(date '+%F %T %z')"
        echo "result=$1"; echo "version=$2"; echo "detail=$3"
        echo "installed_version=$(st_get installed_version)"
        echo "channel=$(conf_get $CONF_DIR/device.conf channel)"
        echo "updater=$UPDATER_VERSION"; echo "---- log ----"; tail -20 "$LOG"
    } > "$f"
    cp "$f" "$LIB/last_report.txt"
    st_set last_result "$1 $2 ($(date '+%F %T'))"
    if [ -n "$NETRC" ] && curl_ftp --max-time 60 -T "$f" "$(ftp_url "reports/$name")"; then
        log "report uploaded reports/$name"
    else
        log "report upload failed (kept $LIB/last_report.txt)"
    fi
    rm -f "$f"
}

# ---------------- health check ---------------------------------------
svc_restarts() { systemctl show -p NRestarts --value "$1" 2>/dev/null; }
health_check() {   # health_check AP_WAS_UP
    local r0 g0 t
    log "health: waiting ${HEALTH_STABLE_SEC}s for services to stay up"
    sleep 15
    r0=$(svc_restarts gnss.service); g0=$(svc_restarts gnss_gui_server.service)
    t=0
    while [ $t -lt "$HEALTH_STABLE_SEC" ]; do
        systemctl is-active --quiet gnss.service || { log "health: gnss.service not active"; return 1; }
        systemctl is-active --quiet gnss_gui_server.service || { log "health: gnss_gui_server not active"; return 1; }
        sleep 10; t=$((t+10))
    done
    [ "$(svc_restarts gnss.service)" = "$r0" ] || { log "health: gnss.service restarting"; return 1; }
    [ "$(svc_restarts gnss_gui_server.service)" = "$g0" ] || { log "health: gnss_gui_server restarting"; return 1; }
    curl -s -o /dev/null --max-time 10 http://127.0.0.1:8080/ || { log "health: UI port 8080 not answering"; return 1; }
    if [ "$1" = "1" ]; then
        ip link show ap0 >/dev/null 2>&1 || { log "health: hotspot ap0 missing"; return 1; }
    fi
    # Java heartbeat: only required if the program had one before the install
    if [ "$2" = "1" ]; then
        fresh "$HEARTBEAT" 90 || { log "health: Java heartbeat missing/old (program hung?)"; return 1; }
    fi
    local i ok=0
    for i in 1 2 3; do ftp_ok && { ok=1; break; }; sleep 20; done
    [ $ok = 1 ] || { log "health: update FTP server not reachable"; return 1; }
    log "health: OK"
    return 0
}

# ---------------- backup / restore -----------------------------------
# backup/<ver>/list lines:  F|path|existed(1/0)   D|path|existed
bk_file() {    # bk_file VERDIR path
    local d=$1 p=$2
    grep -q "^[FD]|$p|" "$d/list" 2>/dev/null && return 0
    if [ -e "$p" ]; then
        mkdir -p "$d/files$(dirname "$p")"
        cp -a "$p" "$d/files$p" || return 1
        echo "F|$p|1" >> "$d/list"
    else
        echo "F|$p|0" >> "$d/list"
    fi
}
bk_dir() {
    local d=$1 p=$2
    if [ -d "$p" ]; then
        mkdir -p "$d/dirs"
        tar -C "$(dirname "$p")" -cf "$d/dirs/$(echo "$p" | tr / _).tar" "$(basename "$p")" || return 1
        echo "D|$p|1" >> "$d/list"
    else
        echo "D|$p|0" >> "$d/list"
    fi
}
restore_backup() {   # restore_backup VERDIR
    local d=$1 kind p ex rc=0
    [ -f "$d/list" ] || return 0
    while IFS='|' read -r kind p ex; do
        [ -n "$p" ] || continue
        if [ "$kind" = F ]; then
            if [ "$ex" = 1 ]; then { cp -a "$d/files$p" "$p.gnss-rb" && mv -f "$p.gnss-rb" "$p"; } || rc=1
            else rm -f "$p"; fi
        else
            rm -rf "$p"
            if [ "$ex" = 1 ]; then tar -C "$(dirname "$p")" -xf "$d/dirs/$(echo "$p" | tr / _).tar" || rc=1; fi
        fi
    done < <(tac "$d/list")
    sync
    return $rc
}

# copy src -> dst atomically, keep owner/mode of an existing dst
put_file() {
    local src=$1 dst=$2 own mode
    mkdir -p "$(dirname "$dst")"
    if [ -e "$dst" ]; then own=$(stat -c %u:%g "$dst"); mode=$(stat -c %a "$dst")
    else
        case "$dst" in $HOME_DIR/*) own=debian:debian ;; *) own=root:root ;; esac
        mode=$(stat -c %a "$src")
    fi
    cp "$src" "$dst.gnss-new" && chown "$own" "$dst.gnss-new" && chmod "$mode" "$dst.gnss-new" \
        && mv -f "$dst.gnss-new" "$dst"
}

# ---------------- CHECK ----------------------------------------------
cmd_check() {
    local ch inst m mver pkg psha psize free
    ftp_init
    ch=$(conf_get $CONF_DIR/device.conf channel); ch=${ch:-stable}
    case "$ch" in stable|pilot) ;; *) die "bad channel '$ch'";; esac
    inst=$(st_get installed_version)
    st_set last_check "$(date '+%F %T')"

    rm -rf "$STAGE.new"; mkdir -p "$STAGE.new"
    ftp_get "$ch/manifest.txt" "$STAGE.new/manifest.txt" 60 || { log "check: cannot download $ch/manifest.txt"; return 2; }
    ftp_get "$ch/manifest.txt.sig" "$STAGE.new/manifest.txt.sig" 60 || { log "check: cannot download signature"; return 2; }
    openssl dgst -sha256 -verify "$PUBKEY" -signature "$STAGE.new/manifest.txt.sig" \
        "$STAGE.new/manifest.txt" >/dev/null 2>&1 || { log "check: SIGNATURE INVALID - ignored"; return 3; }
    m=$STAGE.new/manifest.txt
    mver=$(conf_get "$m" version); pkg=$(conf_get "$m" package)
    psha=$(conf_get "$m" sha256);  psize=$(conf_get "$m" size)
    [ "$(conf_get "$m" channel)" = "$ch" ] || { log "check: manifest channel mismatch"; return 3; }
    echo "$mver" | grep -Eq '^[0-9]+(\.[0-9]+){1,3}$' || { log "check: bad version"; return 3; }
    echo "$pkg" | grep -Eq '^[A-Za-z0-9._-]+\.tar\.gz$' || { log "check: bad package name"; return 3; }
    if ! ver_gt "$mver" "$inst"; then log "check: up to date ($inst)"; rm -rf "$STAGE.new"; return 0; fi
    if grep -qx "$mver" "$LIB/bad_versions" 2>/dev/null; then log "check: $mver failed before - skipped"; rm -rf "$STAGE.new"; return 0; fi
    if [ "$(conf_get "$m" min_updater)" ] && [ "$(conf_get "$m" min_updater)" -gt "$UPDATER_VERSION" ]; then
        log "check: needs updater $(conf_get "$m" min_updater)"; return 3; fi
    if [ "$(conf_get "$m" has_linux)" = yes ] && [ "$ch" = stable ] && [ "$(conf_get "$m" pilot_passed)" != yes ]; then
        log "check: Linux package $mver not passed pilot - REFUSED on stable"; return 3; fi
    if [ "$(st_get staged_version)" = "$mver" ] && [ -d "$STAGE" ]; then
        log "check: $mver already staged"; rm -rf "$STAGE.new"; return 0; fi

    echo "$psize" | grep -Eq '^[0-9]+$' || { log "check: bad size in manifest"; return 3; }
    free=$(df -Pk "$LIB" | awk 'NR==2{print $4}')     # KB, integer
    [ "$free" -gt $(( psize / 1024 * 4 + 102400 )) ] || { log "check: not enough disk space"; return 2; }

    log "check: new version $mver ($pkg, $psize bytes) - downloading"
    mkdir -p "$LIB/download"
    ftp_get "$ch/$pkg" "$LIB/download/$pkg" 1800 || { log "check: download failed (will resume)"; return 2; }
    if [ "$(sha256sum "$LIB/download/$pkg" | cut -d' ' -f1)" != "$psha" ]; then
        log "check: package sha256 mismatch - deleted"; rm -f "$LIB/download/$pkg"; return 3; fi

    if ! precheck "$m" "$LIB/download/$pkg"; then
        rm -rf "$STAGE.new"; rm -f "$LIB/download/$pkg"
        echo "$mver" >> "$LIB/bad_versions"
        report PRECHECK_FAILED "$mver" "package rejected before install - nothing changed"
        return 3
    fi
    rm -rf "$STAGE"; mv "$STAGE.new" "$STAGE"; rm -f "$LIB/download/$pkg"
    st_set staged_version "$mver"; st_set state STAGED
    log "check: $mver STAGED (nothing installed yet)"
    return 10
}

precheck() {   # precheck manifest package  -- NOTHING on the system changes
    local m=$1 p=$2 d=$STAGE.new/pkg f
    mkdir -p "$d"
    tar -tzf "$p" | grep -Eq '(^/|(^|/)\.\.(/|$))' && { log "pre: unsafe path in package"; return 1; }
    tar -tvzf "$p" | grep -vq '^[-d]' && { log "pre: links/special files not allowed"; return 1; }
    tar -xzf "$p" -C "$d" --no-same-owner || { log "pre: unpack failed"; return 1; }
    [ -f "$d/contents.txt" ] || { log "pre: contents.txt missing"; return 1; }
    (cd "$d" && sha256sum --quiet -c contents.txt) || { log "pre: file checksum failed"; return 1; }
    [ "$(cat "$d/VERSION" 2>/dev/null | tr -d '\r\n ')" = "$(conf_get "$m" version)" ] || { log "pre: VERSION mismatch"; return 1; }
    if [ -f "$d/jar/GNSS_Rover_Base.jar" ]; then
        [ "$(head -c2 "$d/jar/GNSS_Rover_Base.jar")" = "PK" ] || { log "pre: jar is not a jar"; return 1; }
        if command -v unzip >/dev/null; then unzip -tq "$d/jar/GNSS_Rover_Base.jar" >/dev/null || { log "pre: jar corrupt"; return 1; }; fi
    fi
    if [ -d "$d/ui" ]; then
        [ -f "$d/ui/index.html" ] && [ -d "$d/ui/ui" ] || { log "pre: ui needs ui/index.html and ui/ui/"; return 1; }
    fi
    if [ -f "$d/server/server.c" ]; then
        log "pre: compiling server.c"
        gcc "$d/server/server.c" -o "$d/server/gnss_gui_server" -pthread > "$STAGE.new/gcc.log" 2>&1 \
            || { log "pre: server.c COMPILE FAILED: $(tail -3 "$STAGE.new/gcc.log" | tr '\n' ' ')"; return 1; }
    fi
    if [ -d "$d/linux" ]; then
        for f in apply.sh verify.sh undo.sh files_touched.txt; do
            [ -f "$d/linux/$f" ] || { log "pre: linux/$f missing - rejected"; return 1; }
        done
        for f in apply.sh verify.sh undo.sh; do bash -n "$d/linux/$f" || { log "pre: linux/$f syntax error"; return 1; }; done
        grep -v '^/' "$d/linux/files_touched.txt" | grep -q . && { log "pre: files_touched must be absolute paths"; return 1; }
    fi
    if [ -f "$d/server.conf" ]; then
        for f in host user password; do [ -n "$(conf_get "$d/server.conf" $f)" ] || { log "pre: server.conf missing $f"; return 1; }; done
    fi
    log "pre: all checks passed"
    return 0
}

# ---------------- INSTALL --------------------------------------------
cmd_install() {
    local ver d bk ap=0 hb=0 changed_jar=0 changed_srv=0 f rel
    [ "$(st_get state)" = STAGED ] || { log "install: nothing staged"; return 0; }
    ver=$(st_get staged_version); d=$STAGE/pkg
    case "$(date +%H%M)" in 15[4-5]?|160?|161?) log "install: daily-reboot window (15:40-16:20) - later"; return 4;; esac
    ftp_init
    touch "$BUSY"
    ip link show ap0 >/dev/null 2>&1 && ap=1
    bk=$BACKUP/$(st_get installed_version)_to_$ver
    rm -rf "$bk"; mkdir -p "$bk"; : > "$bk/list"
    hb=0; fresh "$HEARTBEAT" 90 && hb=1
    echo "$ap" > "$bk/ap_was_up"; echo "$hb" > "$bk/hb_was_up"; st_get installed_version > "$bk/from_version"

    log "install: $ver - backup"
    [ -f "$d/jar/GNSS_Rover_Base.jar" ] && { bk_file "$bk" "$JAR_DST" || return 5; }
    [ -d "$d/ui" ] && { bk_dir "$bk" "$UI_DIR" && bk_file "$bk" "$UI_INDEX" || return 5; }
    [ -f "$d/server/server.c" ] && { bk_file "$bk" "$SRV_C" && bk_file "$bk" "$SRV_BIN" || return 5; }
    if [ -d "$d/files" ]; then
        while IFS= read -r f; do rel=${f#$d/files}; bk_file "$bk" "$rel" || return 5; done < <(find "$d/files" -type f)
    fi
    if [ -d "$d/linux" ]; then
        while IFS= read -r f; do f=$(echo "$f" | tr -d '\r'); [ -n "$f" ] && { bk_file "$bk" "$f" || return 5; }; done < "$d/linux/files_touched.txt"
    fi
    [ -f "$d/server.conf" ] && { bk_file "$bk" "$CONF_DIR/server.conf" || return 5; }
    sync

    st_set state "INSTALLING $ver"
    log "install: $ver - copying files"
    if ! install_parts "$d" "$bk"; then
        log "install: copy failed - rolling back"; rollback "$ver" "$bk" "install step failed"; return 6
    fi
    st_set state "CONFIRMING $ver"
    st_set boot_tries 0

    if health_check "$ap" "$hb"; then
        st_set installed_version "$ver"; st_set state IDLE; st_set staged_version ""
        rm -rf "$STAGE"; prune_backups
        log "install: $ver INSTALLED OK"
        report OK "$ver" "installed"
        return 0
    fi
    rollback "$ver" "$bk" "health check failed"
    return 7
}

install_parts() {  # install_parts PKGDIR BKDIR
    local d=$1 bk=$2 f rel
    if [ -f "$d/jar/GNSS_Rover_Base.jar" ]; then put_file "$d/jar/GNSS_Rover_Base.jar" "$JAR_DST" || return 1; changed_jar=1; fi
    if [ -d "$d/ui" ]; then
        rm -rf "$UI_DIR.gnss-new"; cp -r "$d/ui/ui" "$UI_DIR.gnss-new" || return 1
        chown -R debian:debian "$UI_DIR.gnss-new"; chmod -R u=rwX,go=rX "$UI_DIR.gnss-new"
        rm -rf "$UI_DIR.gnss-old"; [ -d "$UI_DIR" ] && mv "$UI_DIR" "$UI_DIR.gnss-old"
        mv "$UI_DIR.gnss-new" "$UI_DIR" || return 1; rm -rf "$UI_DIR.gnss-old"
        put_file "$d/ui/index.html" "$UI_INDEX" || return 1
    fi
    if [ -f "$d/server/server.c" ]; then
        put_file "$d/server/server.c" "$SRV_C" || return 1
        put_file "$d/server/gnss_gui_server" "$SRV_BIN" || return 1; changed_srv=1
    fi
    if [ -d "$d/files" ]; then
        while IFS= read -r f; do rel=${f#$d/files}; put_file "$f" "$rel" || return 1; done < <(find "$d/files" -type f)
        changed_jar=1
    fi
    if [ -d "$d/linux" ]; then
        log "install: linux/apply.sh"
        (cd "$d/linux" && timeout 300 bash apply.sh) >> "$LOG" 2>&1 || { log "install: apply.sh failed"; run_undo "$d"; return 1; }
        (cd "$d/linux" && timeout 120 bash verify.sh) >> "$LOG" 2>&1 || { log "install: verify.sh failed"; run_undo "$d"; return 1; }
        cp -r "$d/linux" "$bk/linux"     # keep undo.sh for a later rollback
    fi
    if [ -f "$d/server.conf" ]; then
        log "install: testing new server.conf"
        install -m 600 "$d/server.conf" "$CONF_DIR/server.conf.candidate"
        ftp_init "$CONF_DIR/server.conf.candidate"
        if ftp_ok; then mv -f "$CONF_DIR/server.conf.candidate" "$CONF_DIR/server.conf"; log "install: server changed to $FTP_HOST"
        else log "install: new server NOT reachable - keeping old server"; rm -f "$CONF_DIR/server.conf.candidate"; ftp_init; fi
    fi
    sync
    [ $changed_srv = 1 ] && systemctl restart gnss_gui_server.service
    [ $changed_jar = 1 ] && systemctl restart gnss.service
    return 0
}

run_undo() { (cd "$1/linux" && timeout 300 bash undo.sh) >> "$LOG" 2>&1 || log "undo.sh returned error"; }

rollback() {   # rollback VER BKDIR REASON
    local ver=$1 bk=$2
    log "ROLLBACK $ver: $3"
    [ -d "$bk/linux" ] && run_undo "$bk"
    restore_backup "$bk" || log "rollback: some files could not be restored"
    [ -f "$CONF_DIR/server.conf" ] && ftp_init
    systemctl restart gnss_gui_server.service; systemctl restart gnss.service
    echo "$ver" >> "$LIB/bad_versions"
    st_set state IDLE; st_set staged_version ""; rm -rf "$STAGE"
    if health_check "$(cat "$bk/ap_was_up" 2>/dev/null)" "$(cat "$bk/hb_was_up" 2>/dev/null)"; then
        log "rollback: old version running OK"; report ROLLED_BACK "$ver" "$3"
    else
        log "rollback: health still failing after rollback"; report ROLLBACK_UNHEALTHY "$ver" "$3"
    fi
}

prune_backups() { ls -1dt "$BACKUP"/*/ 2>/dev/null | tail -n +3 | xargs -r rm -rf; }

# ---------------- BOOT recovery --------------------------------------
cmd_boot() {
    local s ver bk tries
    s=$(st_get state); ver=${s#* }
    case "$s" in
      "INSTALLING "*)
        bk=$(ls -1dt "$BACKUP"/*_to_"$ver" 2>/dev/null | head -1)
        log "boot: power lost while installing $ver - rolling back"
        ftp_init; rollback "$ver" "$bk" "power lost during install" ;;
      "CONFIRMING "*)
        bk=$(ls -1dt "$BACKUP"/*_to_"$ver" 2>/dev/null | head -1)
        tries=$(( $(st_get boot_tries || echo 0) + 1 )); st_set boot_tries "$tries"
        ftp_init
        if [ "$tries" -gt 2 ]; then rollback "$ver" "$bk" "not confirmed after 2 boots"; return; fi
        log "boot: confirming $ver (try $tries)"
        if health_check "$(cat "$bk/ap_was_up" 2>/dev/null)" "$(cat "$bk/hb_was_up" 2>/dev/null)"; then
            st_set installed_version "$ver"; st_set state IDLE; st_set staged_version ""; rm -rf "$STAGE"
            log "boot: $ver confirmed"; report OK "$ver" "confirmed after reboot"
        else rollback "$ver" "$bk" "health check failed after reboot"; fi ;;
      *) : ;;
    esac
}

# ---------------- UPDATE (timer / UI) --------------------------------
# update [--timer|--manual]
#   --timer : continuous units get a random 0-20 min delay (not right after boot)
#   safe point: install only right after the Java app finished an upload pass
#   (continuous) or reached burst sleep. Max wait: 3 h (timer) / 2 min (manual),
#   then install anyway (30-60 s data gap accepted).
cmd_update() {
    local how=$1 rc maxwait staged_at t up
    rm -f "$INSTALL_NOW"
    up=$(cut -d. -f1 /proc/uptime)
    if [ "$how" = "--timer" ] && [ "$up" -gt 1800 ]; then sleep $(( RANDOM % 1200 )); fi

    publish_status CHECKING
    cmd_check; rc=$?
    publish_status
    [ "$(st_get state)" = STAGED ] || return $rc

    # wait for network time (board has no RTC) - max 5 min
    t=0
    while [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" != yes ] && [ $t -lt 300 ]; do sleep 10; t=$((t+10)); done

    maxwait=10800; [ "$how" = "--manual" ] && maxwait=120
    staged_at=$(stat -c %Y "$STAGE" 2>/dev/null || date +%s)
    log "update: waiting for safe point (max $((maxwait/60)) min)"
    publish_status WAITING
    t=0
    while [ $t -lt $maxwait ]; do
        if [ -f "$SAFE_POINT" ] && [ "$(stat -c %Y "$SAFE_POINT")" -ge "$staged_at" ]; then
            log "update: safe point reached"; break; fi
        if [ -f "$INSTALL_NOW" ]; then
            rm -f "$INSTALL_NOW"
            if [ "$how" != "--manual" ]; then log "update: Install now requested - waiting max 2 min"; how=--manual; maxwait=$(( t + 120 )); fi
        fi
        sleep 10; t=$((t+10))
    done
    [ $t -ge $maxwait ] && log "update: no safe point in time - installing anyway"
    cmd_install
}

# ---------------- UI request (gnss-updater-request.path) -------------
REQ_FILE=$HOME_DIR/gnss/config/update_request.txt
cmd_request() {
    local act
    [ -f "$REQ_FILE" ] && [ ! -L "$REQ_FILE" ] || { rm -f "$REQ_FILE"; return 0; }
    act=$(head -c 64 "$REQ_FILE" | tr -d '\r' | grep -m1 '^action=' | cut -d= -f2)
    rm -f "$REQ_FILE"
    case "$act" in
      check)   log "UI: check requested";   publish_status CHECKING; cmd_check; return 0 ;;
      install) log "UI: install requested"; cmd_update --manual; return $? ;;
      *)       log "UI: ignored unknown request"; return 0 ;;
    esac
}

cmd_status() {
    echo "installed_version=$(st_get installed_version)"
    echo "state=$(st_get state)"; echo "staged_version=$(st_get staged_version)"
    echo "last_check=$(st_get last_check)"; echo "serial=$(serial)"
    echo "channel=$(conf_get $CONF_DIR/device.conf channel)"
    echo "bad_versions=$(cat "$LIB/bad_versions" 2>/dev/null | tr '\n' ' ')"
    echo "---- last log ----"; tail -15 "$LOG" 2>/dev/null
}

# ---------------- main -----------------------------------------------
[ "$(id -u)" = 0 ] || { echo "run as root"; exit 1; }
mkdir -p "$LIB" "$BACKUP"
[ -f "$LIB/installed_version" ] || st_set installed_version 1.0.0
[ -f "$LIB/state" ] || st_set state IDLE

case "$1" in
  status) cmd_status; exit 0 ;;
esac

exec 9>"$LOCKFILE"
if ! flock -n 9; then
    # Another run holds the lock. If it is only WAITING for a safe point,
    # a manual install tells it to install now (max 2 min) instead of queueing.
    want_now=0
    [ "$1" = update ] && [ "$2" = "--manual" ] && want_now=1
    if [ "$1" = request ]; then
        grep -q '^action=install' "$HOME_DIR/gnss/config/update_request.txt" 2>/dev/null && want_now=1
        rm -f "$HOME_DIR/gnss/config/update_request.txt"
    fi
    if [ $want_now = 1 ] && grep -q '^state=WAITING' "$STATUS_DIR/status" 2>/dev/null; then
        touch "$INSTALL_NOW"
        log "another update run is waiting for a safe point - told it to install now (see: gnss-updater status)"
        exit 0
    fi
    echo "Another update run is busy ($(grep '^state=' "$STATUS_DIR/status" 2>/dev/null)) - waiting for it (max 15 min)..."
    { [ "$1" = update ] || [ "$1" = boot ]; } && flock -w 900 9 || {
        echo "another gnss-updater is running - try again later"
        [ "$1" = request ] && log "UI request dropped: updater busy"
        exit 1
    }
fi
HOLDS_LOCK=1

case "$1" in
  check)   cmd_check; rc=$?; [ $rc = 10 ] && rc=0; exit $rc ;;
  install) cmd_install; exit $? ;;
  update)  cmd_update "$2"; exit $? ;;
  boot)    cmd_boot; publish_status; exit 0 ;;
  request) cmd_request; exit $? ;;
  *) echo "usage: gnss-updater check|install|update|boot|status"; exit 1 ;;
esac
