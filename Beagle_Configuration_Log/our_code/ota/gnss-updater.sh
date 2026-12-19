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
#  gnss-updater request        handle a web UI button (check / install /
#                              install_file = files uploaded in the web UI)
#
#  Files:  /etc/gnss-update/server.conf   FTP server (root only)
#          /etc/gnss-update/device.conf   channel=stable|pilot
#          /etc/gnss-update/update_pub.pem  public key
#          /var/lib/gnss-update/          state, staging, backups, log
# =====================================================================
umask 022
export LC_ALL=C PATH=/usr/sbin:/usr/bin:/sbin:/bin

UPDATER_VERSION=3                   # 2: progress + result messages for the web UI
                                    # 3: install from files uploaded in the web UI (FTP server down);
                                    #    update server needed after an install only if it answered before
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
STATE_OVR=""                         # CHECKING / WAITING while those run (Java holds burst sleep on them)
PROGRESS=$STATUS_DIR/progress        # present only while a run is active (step, times)
OUTCOME=$LIB/outcome                 # result of the last run (kept over reboots)
publish_status() {   # publish_status [override-state]
    local tmp
    mkdir -p "$STATUS_DIR"; chmod 755 "$STATUS_DIR"
    tmp=$(mktemp "$STATUS_DIR/status.XXXXXX" 2>/dev/null) || return 0
    {
        echo "state=${1:-${STATE_OVR:-$(st_get state)}}"
        echo "installed_version=$(st_get installed_version)"
        echo "staged_version=$(st_get staged_version)"
        echo "last_check=$(st_get last_check)"
        echo "last_result=$(st_get last_result)"
        echo "now=$(date +%s)"
        echo "updater=$UPDATER_VERSION"
        cat "$OUTCOME" 2>/dev/null
        cat "$PROGRESS" 2>/dev/null
        true      # a missing outcome/progress file is normal - never discard the status
    } > "$tmp" 2>/dev/null && chmod 644 "$tmp" && mv -f "$tmp" "$STATUS_DIR/status" || rm -f "$tmp"
}

# ---------------- progress + result for the web UI --------------------
# A "run" is one Check now (3 steps), one install (6 steps) or one rollback
# (2 steps). The UI draws the bar from these lines and counts down by itself:
#   remaining = (step_start + step_est - now) + future_est      ("at most": *_max)
RUN=""; RUN_AUTO=0; RUN_START=0; STEP=0; STEP_START=0
DL_EST=20; PC_EST=5; WAIT_MAX=120; DLW=""
step_info() {   # step_info N  ->  "pct_from pct_to est_sec max_sec name..."
    local h=$((HEALTH_STABLE_SEC + 20)) k="$RUN:$1"
    case "$k" in
      file:1) echo "0 5 5 60 Reading the uploaded files"; return ;;
      file:2) echo "5 25 5 60 Copying the uploaded package"; return ;;
      file:*) k="install:$1" ;;     # steps 3-6 as a normal install
    esac
    case "$k" in
      check:1|install:1) [ $RUN = check ] && echo -n "0 10 " || echo -n "0 5 "
                         echo "5 80 Connecting to the update server" ;;
      check:2)    echo "10 85 $DL_EST $((DL_EST * 3 + 60)) Downloading the new version" ;;
      install:2)  echo "5 25 $DL_EST $((DL_EST * 3 + 60)) Downloading the new version" ;;
      check:3)    echo "85 100 $PC_EST $((PC_EST * 4 + 30)) Checking the downloaded package" ;;
      install:3)  echo "25 30 $PC_EST $((PC_EST * 4 + 30)) Checking the downloaded package" ;;
      install:4)  echo "30 45 $WAIT_MAX $WAIT_MAX Waiting for a safe moment to install" ;;
      install:5)  echo "45 50 10 60 Installing" ;;
      install:6)  echo "50 100 $h $((h + 180)) Checking that everything works" ;;
      rollback:1) echo "0 10 10 60 Restoring the previous version" ;;
      rollback:2) echo "10 100 $h $((h + 180)) Checking that the previous version works" ;;
      *)          echo "0 100 0 0 Working" ;;
    esac
}
run_steps() { case "$RUN" in check) echo 3;; install|file) echo 6;; rollback) echo 2;; *) echo 1;; esac; }
clean_text() { printf '%s' "$1" | tr -d '\r\n' | cut -c1-400; }

prog() {   # prog STEP "detail" [detail_pct 0-100]   (no-op outside a run)
    [ -n "$RUN" ] || return 0
    local n=$1 pf pt est max name i x e m fe=0 fm=0 tmp
    [ "$n" != "$STEP" ] && { STEP=$n; STEP_START=$(date +%s); }
    read -r pf pt est max name <<< "$(step_info "$n")"
    for ((i = n + 1; i <= $(run_steps); i++)); do
        read -r x x e m x <<< "$(step_info "$i")"; fe=$((fe + e)); fm=$((fm + m))
    done
    mkdir -p "$STATUS_DIR"
    tmp=$(mktemp "$STATUS_DIR/progress.XXXXXX" 2>/dev/null) || return 0
    {
        echo "run=$RUN"; echo "run_auto=$RUN_AUTO"; echo "run_start=$RUN_START"
        echo "step=$n"; echo "steps=$(run_steps)"; echo "step_name=$name"
        echo "detail=$(clean_text "$2")"; echo "detail_pct=${3:-}"
        echo "pct_from=$pf"; echo "pct_to=$pt"
        echo "step_start=$STEP_START"; echo "step_est=$est"; echo "step_max=$max"
        echo "future_est=$fe"; echo "future_max=$fm"
    } > "$tmp" && chmod 644 "$tmp" && mv -f "$tmp" "$PROGRESS" || rm -f "$tmp"
    publish_status
}
run_begin() { RUN=$1; RUN_START=$(date +%s); STEP=0; }
run_end()   { RUN=""; STEP=0; rm -f "$PROGRESS"; publish_status; }
outcome() {  # outcome ok|info|error "message for the user"
    local tmp
    tmp=$(mktemp "$LIB/outcome.XXXXXX" 2>/dev/null) || return 0
    { echo "result_level=$1"; echo "result_msg=$(clean_text "$2")"; echo "result_time=$(date +%s)"; } > "$tmp" \
        && mv -f "$tmp" "$OUTCOME" || rm -f "$tmp"
    publish_status
}
fmt_bytes() { if [ "$1" -ge 1048576 ]; then awk -v b="$1" 'BEGIN{printf "%.1f MB\n", b/1048576}'; else echo "$(( ($1 + 1023) / 1024 )) KB"; fi; }
fmt_dur()   {
    if [ "$1" -lt 60 ]; then echo "$1 s"
    elif [ $(($1 % 60)) = 0 ]; then echo "$(($1 / 60)) min"
    else echo "$(($1 / 60)) min $(($1 % 60)) s"; fi
}

# background watcher: real download size and speed every 2 s
dl_watch_start() {   # dl_watch_start FILE SIZE STEP VERSION
    local f=$1 size=$2 n=$3 v=$4
    (
        trap - EXIT; trap 'exit 0' TERM
        s0=$(stat -c %s "$f" 2>/dev/null || echo 0); t0=$(date +%s)
        while sleep 2; do
            got=$(stat -c %s "$f" 2>/dev/null || echo 0); dt=$(( $(date +%s) - t0 ))
            rate=0; [ $dt -gt 0 ] && rate=$(( (got - s0) / dt ))
            pct=$(( size > 0 ? got * 100 / size : 0 )); [ $pct -gt 100 ] && pct=100
            if [ $rate -gt 0 ]; then
                DL_EST=$(( (size - got) / rate + 1 )); [ $DL_EST -lt 1 ] && DL_EST=1; STEP_START=$(date +%s)
                prog "$n" "Version $v: $(fmt_bytes "$got") of $(fmt_bytes "$size") ($(fmt_bytes "$rate")/s)" "$pct"
            else
                prog "$n" "Version $v: $(fmt_bytes "$got") of $(fmt_bytes "$size") (waiting for data)" "$pct"
            fi
        done
    ) &
    DLW=$!
}
dl_watch_stop() { [ -n "$DLW" ] && { kill "$DLW" 2>/dev/null; wait "$DLW" 2>/dev/null; }; DLW=""; }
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
ftp_get() {    # ftp_get remote local [max-seconds]  (resumable, 3 tries) -> curl exit code
    local i rc=1
    for i in 1 2 3; do
        curl_ftp --max-time "${3:-120}" -C - -o "$2" "$(ftp_url "$1")" && return 0
        rc=$?
        case $rc in 9|67|78) return $rc ;; esac   # denied / login refused / file missing: retry is useless
        sleep 5
    done
    return $rc
}
ftp_ok() { curl_ftp --max-time 30 --list-only "$(ftp_url "")" >/dev/null; }
ftp_fail_msg() {   # ftp_fail_msg CURL_RC CHANNEL  -> text for the web UI (no address / password)
    case $1 in
      6|7|28) echo "Cannot connect to the update server. Check the internet connection of the device." ;;
      67)     echo "The update server refused the login (user name or password wrong)." ;;
      9|78)   echo "No update was found on the update server for channel '$2' (file missing)." ;;
      *)      echo "Download from the update server failed (network error $1)." ;;
    esac
}

cleanup() {
    dl_watch_stop; [ -n "$NETRC" ] && rm -f "$NETRC"; rm -f "$BUSY"
    [ -n "$HOLDS_LOCK" ] && { rm -f "$PROGRESS"; publish_status; }
}
trap cleanup EXIT
trap 'exit 143' TERM INT     # stopped by systemd: still run cleanup (clears the UI progress bar)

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
HEALTH_REASON=""   # plain-language reason of the last failed health check (for the web UI)
hfail() { HEALTH_REASON=$2; log "health: $1"; return 1; }
health_check() {   # health_check AP_WAS_UP HB_WAS_UP [FTP_WAS_UP]   (progress: current RUN/STEP)
    local r0 g0 t
    HEALTH_REASON=""
    log "health: waiting ${HEALTH_STABLE_SEC}s for services to stay up"
    prog "$STEP" "Waiting for the program and web server to start"
    sleep 15
    r0=$(svc_restarts gnss.service); g0=$(svc_restarts gnss_gui_server.service)
    t=0
    while [ $t -lt "$HEALTH_STABLE_SEC" ]; do
        prog "$STEP" "Program and web server running for $t s of $HEALTH_STABLE_SEC s"
        systemctl is-active --quiet gnss.service || { hfail "gnss.service not active" "the GNSS program stopped"; return 1; }
        systemctl is-active --quiet gnss_gui_server.service || { hfail "gnss_gui_server not active" "the web server stopped"; return 1; }
        sleep 10; t=$((t+10))
    done
    prog "$STEP" "Checking web page, hotspot, program heartbeat and update server"
    [ "$(svc_restarts gnss.service)" = "$r0" ] || { hfail "gnss.service restarting" "the GNSS program kept restarting"; return 1; }
    [ "$(svc_restarts gnss_gui_server.service)" = "$g0" ] || { hfail "gnss_gui_server restarting" "the web server kept restarting"; return 1; }
    curl -s -o /dev/null --max-time 10 http://127.0.0.1:8080/ || { hfail "UI port 8080 not answering" "the web page did not answer"; return 1; }
    if [ "$1" = "1" ]; then
        ip link show ap0 >/dev/null 2>&1 || { hfail "hotspot ap0 missing" "the Wi-Fi hotspot disappeared"; return 1; }
    fi
    # Java heartbeat: only required if the program had one before the install
    if [ "$2" = "1" ]; then
        fresh "$HEARTBEAT" 90 || { hfail "Java heartbeat missing/old (program hung?)" "the GNSS program stopped responding"; return 1; }
    fi
    # update server: only required if it answered before the install (empty = old backup = required)
    if [ "${3:-1}" != 0 ]; then
        local i ok=0
        for i in 1 2 3; do ftp_ok && { ok=1; break; }; sleep 20; done
        [ $ok = 1 ] || { hfail "update FTP server not reachable" "the update server could not be reached afterwards"; return 1; }
    else
        log "health: update server not checked (it was not reachable before the install)"
    fi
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

# ---------------- MANIFEST CHECKS (server download and uploaded files) ----
# check_manifest DIR MODE    DIR has manifest.txt + manifest.txt.sig, MODE server|file
#   sets MVER PKG PSHA PSIZE;  returns 0 = go on, 1 = nothing to do, 3 = refused
#   (1 and 3 have set the message for the web UI)
#   server: the manifest channel must be the device channel.
#   file:   a pilot or a stable release is accepted; a package that changes Linux
#           settings still needs pilot_passed=yes unless this device is on pilot.
MVER=""; PKG=""; PSHA=""; PSIZE=""
check_manifest() {
    local d=$1 mode=$2 m=$1/manifest.txt ch mch inst src lp NC="Nothing was changed."
    ch=$(conf_get $CONF_DIR/device.conf channel); ch=${ch:-stable}
    inst=$(st_get installed_version)
    if [ "$mode" = server ]; then src="on the update server"; lp=check; else src="in the uploaded files"; lp=file; fi
    openssl dgst -sha256 -verify "$PUBKEY" -signature "$d/manifest.txt.sig" "$m" >/dev/null 2>&1 || {
        log "$lp: SIGNATURE INVALID - ignored"
        outcome error "The update $src is NOT signed with the company key and was ignored for safety. $NC"; return 3; }
    MVER=$(conf_get "$m" version); PKG=$(conf_get "$m" package)
    PSHA=$(conf_get "$m" sha256);  PSIZE=$(conf_get "$m" size); mch=$(conf_get "$m" channel)
    local BAD="The version list $src is invalid and was ignored. $NC"
    if [ "$mode" = server ]; then
        [ "$mch" = "$ch" ] || { log "$lp: manifest channel mismatch"; outcome error "$BAD"; return 3; }
    else
        case "$mch" in stable|pilot) ;; *) log "$lp: bad channel in manifest"; outcome error "$BAD"; return 3;; esac
    fi
    echo "$MVER" | grep -Eq '^[0-9]+(\.[0-9]+){1,3}$' || { log "$lp: bad version"; outcome error "$BAD"; return 3; }
    echo "$PKG" | grep -Eq '^[A-Za-z0-9._-]+\.tar\.gz$' || { log "$lp: bad package name"; outcome error "$BAD"; return 3; }
    if ! ver_gt "$MVER" "$inst"; then
        if [ "$mode" = server ]; then log "check: up to date ($inst)"
            outcome ok "Up to date. Version $inst is the newest version."; return 1; fi
        log "file: $MVER is not newer than $inst - refused"
        outcome error "Version $MVER is not newer than the installed version $inst, so it was not installed. $NC"; return 3
    fi
    if grep -qx "$MVER" "$LIB/bad_versions" 2>/dev/null; then log "$lp: $MVER failed before - skipped"
        outcome error "Version $MVER failed before on this device and is skipped. A newer version is needed."
        [ "$mode" = server ] && return 1; return 3; fi
    if [ "$(conf_get "$m" min_updater)" ] && [ "$(conf_get "$m" min_updater)" -gt "$UPDATER_VERSION" ]; then
        log "$lp: needs updater $(conf_get "$m" min_updater)"
        outcome error "Version $MVER needs a newer updater on this device. $NC"; return 3; fi
    if [ "$(conf_get "$m" has_linux)" = yes ] && [ "$ch" != pilot ] && [ "$(conf_get "$m" pilot_passed)" != yes ]; then
        log "$lp: Linux package $MVER not passed pilot - REFUSED on $ch"
        outcome error "Version $MVER changes Linux settings and has not passed pilot testing yet, so it is not allowed on this device (channel $ch). $NC"; return 3; fi
    echo "$PSIZE" | grep -Eq '^[0-9]+$' || { log "$lp: bad size in manifest"; outcome error "$BAD"; return 3; }
    return 0
}

# ---------------- CHECK ----------------------------------------------
cmd_check() {
    local ch inst m mver pkg psha psize free need rc srv=""
    ftp_init
    ch=$(conf_get $CONF_DIR/device.conf channel); ch=${ch:-stable}
    case "$ch" in stable|pilot) ;; *) outcome error "Invalid update channel '$ch' in device settings."; die "bad channel '$ch'";; esac
    inst=$(st_get installed_version)
    st_set last_check "$(date '+%F %T')"
    local NC="Nothing was changed."

    prog 1 "Reading the version list (channel $ch)"
    rm -rf "$STAGE.new"; mkdir -p "$STAGE.new"
    ftp_get "$ch/manifest.txt" "$STAGE.new/manifest.txt" 60 || { rc=$?
        log "check: cannot download $ch/manifest.txt (curl $rc)"; outcome error "$(ftp_fail_msg $rc "$ch") $NC"; return 2; }
    ftp_get "$ch/manifest.txt.sig" "$STAGE.new/manifest.txt.sig" 60 || { rc=$?
        log "check: cannot download signature (curl $rc)"; outcome error "$(ftp_fail_msg $rc "$ch") (signature file) $NC"; return 2; }
    check_manifest "$STAGE.new" server; rc=$?
    [ $rc = 1 ] && { rm -rf "$STAGE.new"; return 0; }
    [ $rc = 0 ] || return 3
    m=$STAGE.new/manifest.txt
    mver=$MVER; pkg=$PKG; psha=$PSHA; psize=$PSIZE
    if [ "$(st_get staged_version)" = "$mver" ] && [ -d "$STAGE" ]; then
        log "check: $mver already staged"; rm -rf "$STAGE.new"
        outcome info "Version $mver is downloaded and checked. Press Install now to install it."; return 0; fi

    free=$(df -Pk "$LIB" | awk 'NR==2{print $4}')     # KB, integer
    need=$(( psize / 1024 * 4 + 102400 ))
    [ "$free" -gt "$need" ] || { log "check: not enough disk space"
        outcome error "Not enough free space on the device for version $mver (needs $((need / 1024)) MB, free $((free / 1024)) MB). $NC"; return 2; }

    log "check: new version $mver ($pkg, $psize bytes) - downloading"
    mkdir -p "$LIB/download"
    DL_EST=$(( psize / 50000 + 5 ))
    prog 2 "Version $mver: $(fmt_bytes "$(stat -c %s "$LIB/download/$pkg" 2>/dev/null || echo 0)") of $(fmt_bytes "$psize")" 0
    dl_watch_start "$LIB/download/$pkg" "$psize" 2 "$mver"
    ftp_get "$ch/$pkg" "$LIB/download/$pkg" 1800; rc=$?
    dl_watch_stop
    [ $rc = 0 ] || { log "check: download failed (will resume)"
        outcome error "Download of version $mver failed: $(ftp_fail_msg $rc "$ch") The download continues automatically at the next check. $NC"; return 2; }
    prog 2 "Version $mver: $(fmt_bytes "$psize") of $(fmt_bytes "$psize")" 100
    if [ "$(sha256sum "$LIB/download/$pkg" | cut -d' ' -f1)" != "$psha" ]; then
        log "check: package sha256 mismatch - deleted"; rm -f "$LIB/download/$pkg"
        outcome error "The downloaded file of version $mver was damaged and was deleted. It is downloaded again at the next check. $NC"; return 3; fi

    tar -tzf "$LIB/download/$pkg" 2>/dev/null | grep -q 'server/server\.c$' && { PC_EST=45; srv=", compiling the web server"; }
    prog 3 "Version $mver: checking files$srv"
    if ! precheck "$m" "$LIB/download/$pkg"; then
        rm -rf "$STAGE.new"; rm -f "$LIB/download/$pkg"
        echo "$mver" >> "$LIB/bad_versions"
        report PRECHECK_FAILED "$mver" "package rejected before install - nothing changed"
        outcome error "Version $mver was rejected before installing: $PRE_REASON. $NC This version will not be tried again."
        return 3
    fi
    rm -rf "$STAGE"; mv "$STAGE.new" "$STAGE"; rm -f "$LIB/download/$pkg"
    st_set staged_version "$mver"; st_set state STAGED
    log "check: $mver STAGED (nothing installed yet)"
    outcome info "Version $mver is downloaded and checked. Press Install now to install it."
    return 10
}

PRE_REASON=""
pfail() { PRE_REASON=$1; log "pre: $1"; return 1; }
precheck() {   # precheck manifest package  -- NOTHING on the system changes
    local m=$1 p=$2 d=$STAGE.new/pkg f
    PRE_REASON=""
    mkdir -p "$d"
    tar -tzf "$p" | grep -Eq '(^/|(^|/)\.\.(/|$))' && { pfail "unsafe path in package"; return 1; }
    tar -tvzf "$p" | grep -vq '^[-d]' && { pfail "links/special files not allowed"; return 1; }
    tar -xzf "$p" -C "$d" --no-same-owner || { pfail "unpack failed"; return 1; }
    [ -f "$d/contents.txt" ] || { pfail "contents.txt missing"; return 1; }
    (cd "$d" && sha256sum --quiet -c contents.txt) || { pfail "file checksum failed"; return 1; }
    [ "$(cat "$d/VERSION" 2>/dev/null | tr -d '\r\n ')" = "$(conf_get "$m" version)" ] || { pfail "VERSION mismatch"; return 1; }
    if [ -f "$d/jar/GNSS_Rover_Base.jar" ]; then
        [ "$(head -c2 "$d/jar/GNSS_Rover_Base.jar")" = "PK" ] || { pfail "jar is not a jar"; return 1; }
        if command -v unzip >/dev/null; then unzip -tq "$d/jar/GNSS_Rover_Base.jar" >/dev/null || { pfail "jar corrupt"; return 1; }; fi
    fi
    if [ -d "$d/ui" ]; then
        [ -f "$d/ui/index.html" ] && [ -d "$d/ui/ui" ] || { pfail "ui needs ui/index.html and ui/ui/"; return 1; }
    fi
    if [ -f "$d/server/server.c" ]; then
        log "pre: compiling server.c"
        gcc "$d/server/server.c" -o "$d/server/gnss_gui_server" -pthread > "$STAGE.new/gcc.log" 2>&1 \
            || { pfail "server.c COMPILE FAILED: $(tail -3 "$STAGE.new/gcc.log" | tr '\n' ' ')"; return 1; }
    fi
    if [ -d "$d/linux" ]; then
        for f in apply.sh verify.sh undo.sh files_touched.txt; do
            [ -f "$d/linux/$f" ] || { pfail "linux/$f missing - rejected"; return 1; }
        done
        for f in apply.sh verify.sh undo.sh; do bash -n "$d/linux/$f" || { pfail "linux/$f syntax error"; return 1; }; done
        grep -v '^/' "$d/linux/files_touched.txt" | grep -q . && { pfail "files_touched must be absolute paths"; return 1; }
    fi
    if [ -f "$d/server.conf" ]; then
        for f in host user password; do [ -n "$(conf_get "$d/server.conf" $f)" ] || { pfail "server.conf missing $f"; return 1; }; done
    fi
    log "pre: all checks passed"
    return 0
}

# ---------------- INSTALL --------------------------------------------
backup_parts() {   # backup_parts PKGDIR BKDIR   (nothing on the system changes)
    local d=$1 bk=$2 f rel
    [ -f "$d/jar/GNSS_Rover_Base.jar" ] && { bk_file "$bk" "$JAR_DST" || return 1; }
    [ -d "$d/ui" ] && { bk_dir "$bk" "$UI_DIR" && bk_file "$bk" "$UI_INDEX" || return 1; }
    [ -f "$d/server/server.c" ] && { bk_file "$bk" "$SRV_C" && bk_file "$bk" "$SRV_BIN" || return 1; }
    if [ -d "$d/files" ]; then
        while IFS= read -r f; do rel=${f#$d/files}; bk_file "$bk" "$rel" || return 1; done < <(find "$d/files" -type f)
    fi
    if [ -d "$d/linux" ]; then
        while IFS= read -r f; do f=$(echo "$f" | tr -d '\r'); [ -n "$f" ] && { bk_file "$bk" "$f" || return 1; }; done < "$d/linux/files_touched.txt"
    fi
    [ -f "$d/server.conf" ] && { bk_file "$bk" "$CONF_DIR/server.conf" || return 1; }
    sync
    return 0
}

cmd_install() {
    local ver d bk ap=0 hb=0 fw=1 changed_jar=0 changed_srv=0 from
    [ "$(st_get state)" = STAGED ] || { log "install: nothing staged"; outcome info "Nothing to install. Press Check now first."; return 0; }
    ver=$(st_get staged_version); d=$STAGE/pkg; from=$(st_get installed_version)
    case "$(date +%H%M)" in 15[4-5]?|160?|161?) log "install: daily-reboot window (15:40-16:20) - later"
        outcome error "Updates are not installed between 15:40 and 16:20 (daily restart of the device). Version $ver stays downloaded - try again after 16:20."
        return 4;; esac
    ftp_init
    prog 5 "Checking the connection to the update server"
    fw=0; ftp_ok && fw=1
    [ $fw = 1 ] || log "install: update server not reachable now - not required after the install"
    touch "$BUSY"
    ip link show ap0 >/dev/null 2>&1 && ap=1
    bk=$BACKUP/${from}_to_$ver
    rm -rf "$bk"; mkdir -p "$bk"; : > "$bk/list"
    hb=0; fresh "$HEARTBEAT" 90 && hb=1
    echo "$ap" > "$bk/ap_was_up"; echo "$hb" > "$bk/hb_was_up"; echo "$from" > "$bk/from_version"
    echo "$fw" > "$bk/ftp_was_up"

    prog 5 "Making a backup of version $from"
    log "install: $ver - backup"
    if ! backup_parts "$d" "$bk"; then
        log "install: backup failed - nothing installed"
        outcome error "Could not make a backup of version $from (disk full?), so version $ver was NOT installed. Nothing was changed."
        return 5
    fi

    st_set state "INSTALLING $ver"
    prog 5 "Copying the files of version $ver"
    log "install: $ver - copying files"
    if ! install_parts "$d" "$bk"; then
        log "install: copy failed - rolling back"; rollback "$ver" "$bk" "the installation step failed"; return 6
    fi
    st_set state "CONFIRMING $ver"
    st_set boot_tries 0

    prog 6 "Checking version $ver"
    if health_check "$ap" "$hb" "$fw"; then
        st_set installed_version "$ver"; st_set state IDLE; st_set staged_version ""
        rm -rf "$STAGE"; prune_backups
        log "install: $ver INSTALLED OK"
        report OK "$ver" "installed"
        outcome ok "Version $ver installed and working (took $(fmt_dur $(( $(date +%s) - RUN_START ))))."
        return 0
    fi
    rollback "$ver" "$bk" "health check failed: $HEALTH_REASON"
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
    { [ $changed_srv = 1 ] || [ $changed_jar = 1 ]; } && prog "$STEP" "Restarting the program / web server (the page may not answer for a few seconds)"
    [ $changed_srv = 1 ] && systemctl restart gnss_gui_server.service
    [ $changed_jar = 1 ] && systemctl restart gnss.service
    return 0
}

run_undo() { (cd "$1/linux" && timeout 300 bash undo.sh) >> "$LOG" 2>&1 || log "undo.sh returned error"; }

rollback() {   # rollback VER BKDIR REASON
    local ver=$1 bk=$2 why=$3 prev
    prev=$(cat "$bk/from_version" 2>/dev/null); prev=${prev:-the previous version}
    log "ROLLBACK $ver: $why"
    run_begin rollback
    prog 1 "Update to $ver failed ($why) - restoring version $prev"
    [ -d "$bk/linux" ] && run_undo "$bk"
    restore_backup "$bk" || log "rollback: some files could not be restored"
    [ -f "$CONF_DIR/server.conf" ] && ftp_init
    prog 1 "Restarting the program / web server (the page may not answer for a few seconds)"
    systemctl restart gnss_gui_server.service; systemctl restart gnss.service
    echo "$ver" >> "$LIB/bad_versions"
    st_set state IDLE; st_set staged_version ""; rm -rf "$STAGE"
    prog 2 "Checking version $prev"
    if health_check "$(cat "$bk/ap_was_up" 2>/dev/null)" "$(cat "$bk/hb_was_up" 2>/dev/null)" "$(cat "$bk/ftp_was_up" 2>/dev/null)"; then
        log "rollback: old version running OK"; report ROLLED_BACK "$ver" "$why"
        outcome error "Update to version $ver failed ($why). Version $prev was restored and is working. Version $ver will not be tried again."
    else
        log "rollback: health still failing after rollback"; report ROLLBACK_UNHEALTHY "$ver" "$why"
        outcome error "Update to version $ver failed ($why). Version $prev was restored, but the device still reports a problem ($HEALTH_REASON). Please contact support."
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
        ftp_init; rollback "$ver" "$bk" "the device restarted during the installation" ;;
      "CONFIRMING "*)
        bk=$(ls -1dt "$BACKUP"/*_to_"$ver" 2>/dev/null | head -1)
        tries=$(( $(st_get boot_tries || echo 0) + 1 )); st_set boot_tries "$tries"
        ftp_init
        if [ "$tries" -gt 2 ]; then rollback "$ver" "$bk" "not confirmed after 2 restarts"; return; fi
        log "boot: confirming $ver (try $tries)"
        run_begin install; STEP=5
        prog 6 "The device restarted during the check - checking version $ver again"
        if health_check "$(cat "$bk/ap_was_up" 2>/dev/null)" "$(cat "$bk/hb_was_up" 2>/dev/null)" "$(cat "$bk/ftp_was_up" 2>/dev/null)"; then
            st_set installed_version "$ver"; st_set state IDLE; st_set staged_version ""; rm -rf "$STAGE"
            log "boot: $ver confirmed"; report OK "$ver" "confirmed after reboot"
            outcome ok "Version $ver installed and working (confirmed after a restart of the device)."
        else rollback "$ver" "$bk" "health check failed after a restart: $HEALTH_REASON"; fi ;;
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

    run_begin install; [ "$how" = "--timer" ] && RUN_AUTO=1
    STATE_OVR=CHECKING; publish_status
    cmd_check; rc=$?
    STATE_OVR=""; publish_status
    [ "$(st_get state)" = STAGED ] || { run_end; return $rc; }

    maxwait=10800; [ "$how" = "--manual" ] && maxwait=120
    wait_and_install "$how" "$maxwait"; rc=$?
    run_end
    return $rc
}

# wait_and_install HOW MAXWAIT   (something is STAGED): network time, safe point, install
wait_and_install() {
    local how=$1 maxwait=$2 rc staged_at t
    STATE_OVR=WAITING
    # wait for network time (board has no RTC) - max 5 min
    t=0
    if [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" != yes ]; then
        WAIT_MAX=$((300 + maxwait)); prog 4 "Waiting for the network time (max 5 min), then for a safe moment"
        while [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" != yes ] && [ $t -lt 300 ]; do sleep 10; t=$((t+10)); done
    fi

    staged_at=$(stat -c %Y "$STAGE" 2>/dev/null || date +%s)
    log "update: waiting for safe point (max $((maxwait/60)) min)"
    WAIT_MAX=$maxwait; STEP=0
    prog 4 "Waiting until the current data upload is finished (max $(fmt_dur $maxwait))"
    t=0
    while [ $t -lt $maxwait ]; do
        if [ -f "$SAFE_POINT" ] && [ "$(stat -c %Y "$SAFE_POINT")" -ge "$staged_at" ]; then
            log "update: safe point reached"; break; fi
        if [ -f "$INSTALL_NOW" ]; then
            rm -f "$INSTALL_NOW"
            if [ "$how" != "--manual" ]; then
                log "update: Install now requested - waiting max 2 min"; how=--manual; maxwait=$(( t + 120 ))
                RUN_AUTO=0; WAIT_MAX=120; STEP=0
                prog 4 "Install now pressed - waiting until the current data upload is finished (max 2 min)"
            fi
        fi
        sleep 10; t=$((t+10))
    done
    [ $t -ge $maxwait ] && log "update: no safe point in time - installing anyway"
    STATE_OVR=""
    cmd_install; rc=$?
    return $rc
}

# ---------------- INSTALL FROM UPLOADED FILES (update server down) ---
# The web page stores manifest.txt, manifest.txt.sig and the package in
# $UPLOAD_DIR (written by the web server: NOT trusted). The files are copied to
# root-only folders first and checked exactly like a download: company
# signature, version, checksum, pre-check. Then the normal install (backup,
# health check, automatic rollback). See check_manifest for the channel rule.
UPLOAD_DIR=$HOME_DIR/gnss/config/ota_upload
up_clear() { [ -d "$UPLOAD_DIR" ] && [ ! -L "$UPLOAD_DIR" ] && find "$UPLOAD_DIR" -mindepth 1 -maxdepth 1 -delete 2>/dev/null; true; }
up_copy() {   # up_copy NAME DEST MAXBYTES  -> 0 ok, 1 missing / not a plain file, 2 too big
    local f=$UPLOAD_DIR/$1
    [ ! -L "$UPLOAD_DIR" ] && [ -f "$f" ] && [ ! -L "$f" ] || return 1
    [ "$(stat -c %s "$f")" -le "$3" ] || return 2
    cp -- "$f" "$2"
}
cmd_install_file() {
    local w=$LIB/upload m rc free need srv="" NC="Nothing was changed."
    log "file: install from uploaded files"
    prog 1 "Reading the uploaded files"
    rm -rf "$w" "$STAGE.new"; mkdir -p "$w" "$STAGE.new"; chmod 700 "$w"
    if ! up_copy manifest.txt "$STAGE.new/manifest.txt" 65536 || ! up_copy manifest.txt.sig "$STAGE.new/manifest.txt.sig" 65536; then
        log "file: manifest.txt / manifest.txt.sig missing"; up_clear; rm -rf "$w" "$STAGE.new"
        outcome error "The uploaded files are incomplete (manifest.txt or manifest.txt.sig is missing). Please upload the 3 files of one release folder again. $NC"
        return 3; fi
    m=$STAGE.new/manifest.txt
    check_manifest "$STAGE.new" file || { up_clear; rm -rf "$w" "$STAGE.new"; return 3; }
    free=$(df -Pk "$LIB" | awk 'NR==2{print $4}')
    need=$(( PSIZE / 1024 * 4 + 102400 ))
    [ "$free" -gt "$need" ] || { log "file: not enough disk space"; up_clear; rm -rf "$w" "$STAGE.new"
        outcome error "Not enough free space on the device for version $MVER (needs $((need / 1024)) MB, free $((free / 1024)) MB). $NC"; return 3; }

    prog 2 "Version $MVER: copying the uploaded package ($(fmt_bytes "$PSIZE"))" 0
    up_copy "$PKG" "$w/$PKG" "$PSIZE"; rc=$?
    up_clear
    [ $rc = 0 ] || { log "file: package $PKG missing or too big (rc $rc)"; rm -rf "$w" "$STAGE.new"
        outcome error "The package file $PKG named in manifest.txt was not uploaded or has the wrong size. Please upload the 3 files of one release folder again. $NC"
        return 3; }
    if [ "$(stat -c %s "$w/$PKG")" != "$PSIZE" ] || [ "$(sha256sum "$w/$PKG" | cut -d' ' -f1)" != "$PSHA" ]; then
        log "file: package size/sha256 does not match the manifest"; rm -rf "$w" "$STAGE.new"
        outcome error "The uploaded package of version $MVER is damaged or does not belong to this manifest.txt. Please upload the 3 files again. $NC"
        return 3; fi
    prog 2 "Version $MVER: $(fmt_bytes "$PSIZE") copied and checked" 100

    tar -tzf "$w/$PKG" 2>/dev/null | grep -q 'server/server\.c$' && { PC_EST=45; srv=", compiling the web server"; }
    prog 3 "Version $MVER: checking files$srv"
    if ! precheck "$m" "$w/$PKG"; then
        rm -rf "$STAGE.new" "$w"
        echo "$MVER" >> "$LIB/bad_versions"
        report PRECHECK_FAILED "$MVER" "uploaded package rejected before install - nothing changed"
        outcome error "Version $MVER was rejected before installing: $PRE_REASON. $NC This version will not be tried again."
        return 3
    fi
    rm -rf "$STAGE"; mv "$STAGE.new" "$STAGE"; rm -rf "$w"
    st_set staged_version "$MVER"; st_set state STAGED
    log "file: $MVER STAGED from uploaded files"
    return 10
}

# ---------------- UI request (gnss-updater-request.path) -------------
REQ_FILE=$HOME_DIR/gnss/config/update_request.txt
cmd_request() {
    local act rc=0 t0
    [ -f "$REQ_FILE" ] && [ ! -L "$REQ_FILE" ] || { rm -f "$REQ_FILE"; return 0; }
    act=$(head -c 64 "$REQ_FILE" | tr -d '\r' | grep -m1 '^action=' | cut -d= -f2)
    rm -f "$REQ_FILE"
    t0=$(date +%s)
    case "$act" in
      check)   log "UI: check requested"
               run_begin check; STATE_OVR=CHECKING; publish_status
               cmd_check; STATE_OVR=""; run_end ;;
      install) log "UI: install requested"; cmd_update --manual; rc=$? ;;
      install_file)
               log "UI: install from uploaded files requested"
               run_begin file; STATE_OVR=CHECKING; publish_status
               ftp_init; cmd_install_file; rc=$?
               STATE_OVR=""; publish_status
               if [ $rc = 10 ]; then wait_and_install --manual 120; rc=$?; fi
               run_end ;;
      *)       log "UI: ignored unknown request"; return 0 ;;
    esac
    drop_repeat_request "$act" "$t0"
    return $rc
}
# A button pressed again (old page, second tab, ...) while this run was busy waits
# in update_request.txt and would start a new run right after this one. That run
# is not needed and would replace the result message - drop it. Exception: Install
# pressed during a Check is a real new wish and is kept.
drop_repeat_request() {   # drop_repeat_request ACTION_DONE RUN_START
    local a
    [ -f "$REQ_FILE" ] && [ "$(stat -c %Y "$REQ_FILE" 2>/dev/null || echo 0)" -ge "$2" ] || return 0
    a=$(head -c 64 "$REQ_FILE" | tr -d '\r' | grep -m1 '^action=' | cut -d= -f2)
    [ "$1" = check ] && [ "$a" = install ] && return 0
    rm -f "$REQ_FILE"
    log "UI: '$a' pressed again during the run - not needed, ignored"
}

cmd_status() {
    echo "installed_version=$(st_get installed_version)"
    echo "state=$(st_get state)"; echo "staged_version=$(st_get staged_version)"
    echo "last_check=$(st_get last_check)"; echo "serial=$(serial)"
    echo "channel=$(conf_get $CONF_DIR/device.conf channel)"
    echo "bad_versions=$(cat "$LIB/bad_versions" 2>/dev/null | tr '\n' ' ')"
    echo "updater=$UPDATER_VERSION"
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
        grep -qx 'action=install' "$HOME_DIR/gnss/config/update_request.txt" 2>/dev/null && want_now=1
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
        if [ "$1" = request ]; then
            log "UI request dropped: updater busy"
            # shown only if the other run has no progress bar yet (e.g. its random start delay)
            [ -f "$PROGRESS" ] || outcome info "An automatic update check is already running. Please press the button again in a few minutes."
        fi
        exit 1
    }
fi
HOLDS_LOCK=1

case "$1" in
  check)   run_begin check; cmd_check; rc=$?; run_end; [ $rc = 10 ] && rc=0; exit $rc ;;
  install) run_begin install; STEP=4; cmd_install; rc=$?; run_end; exit $rc ;;
  update)  cmd_update "$2"; exit $? ;;
  boot)    cmd_boot; run_end; exit 0 ;;
  request) cmd_request; exit $? ;;
  *) echo "usage: gnss-updater check|install|update|boot|status"; exit 1 ;;
esac
