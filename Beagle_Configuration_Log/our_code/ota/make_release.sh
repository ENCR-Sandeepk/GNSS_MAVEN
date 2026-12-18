#!/bin/bash
# =====================================================================
#  make_release.sh  --  build a SIGNED OTA package on the PC (Git Bash)
#
#  First time only:   bash make_release.sh keys
#        -> keys/update_priv.pem  (SECRET - back it up, never upload)
#        -> keys/update_pub.pem   (goes to every device)
#
#  Build:  bash make_release.sh build VERSION [jar] [ui] [server] [files] [linux] [serverconf]
#     parts are taken from the project (D:\ClaudeWorkSpace\GNSS_Rover_Base):
#        jar        target/GNSS_Rover_Base.jar
#        ui         gnss/index.html + gnss/ui/
#        server     server.c            (compiled on the device)
#        files      ota_parts/files/    (mirror of absolute paths, e.g.
#                                        ota_parts/files/home/debian/x.txt)
#        linux      ota_parts/linux/    (apply.sh verify.sh undo.sh files_touched.txt)
#        serverconf ota_parts/server.conf  (switch devices to a new FTP server)
#     output: release/<VERSION>/pilot/  -> upload its 3 files to FTP <folder>/pilot/
#
#  Promote after pilot devices report OK:
#        bash make_release.sh promote VERSION
#     output: release/<VERSION>/stable/ -> upload to FTP <folder>/stable/
# =====================================================================
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
PROJ="${PROJ:-$HERE/../../..}"
KEYS="$HERE/keys"
OUT="$HERE/release"

sign() { openssl dgst -sha256 -sign "$KEYS/update_priv.pem" -out "$1.sig" "$1"; }

manifest() {  # manifest DIR VERSION CHANNEL PKG HAS_LINUX PILOT_PASSED
    local p="$1/$4"
    {
        echo "version=$2"; echo "channel=$3"; echo "package=$4"
        echo "sha256=$(sha256sum "$p" | cut -d' ' -f1)"
        echo "size=$(stat -c %s "$p")"
        echo "has_linux=$5"; echo "pilot_passed=$6"; echo "min_updater=1"
        echo "created=$(date '+%F %T')"
    } > "$1/manifest.txt"
    sign "$1/manifest.txt"
    openssl dgst -sha256 -verify "$KEYS/update_pub.pem" -signature "$1/manifest.txt.sig" "$1/manifest.txt"
}

case "$1" in
keys)
    [ -f "$KEYS/update_priv.pem" ] && { echo "keys already exist - NOT overwritten"; exit 1; }
    mkdir -p "$KEYS"
    openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:3072 -out "$KEYS/update_priv.pem"
    openssl pkey -in "$KEYS/update_priv.pem" -pubout -out "$KEYS/update_pub.pem"
    echo "Created $KEYS/update_priv.pem (BACK IT UP, keep secret) and update_pub.pem"
    ;;
build)
    VER="$2"; shift 2 || true
    echo "$VER" | grep -Eq '^[0-9]+(\.[0-9]+){1,3}$' || { echo "usage: build X.Y.Z parts..."; exit 1; }
    [ -f "$KEYS/update_priv.pem" ] || { echo "run: bash make_release.sh keys"; exit 1; }
    [ $# -gt 0 ] || { echo "name at least one part"; exit 1; }
    W=$(mktemp -d); HAS_LINUX=no
    for part in "$@"; do
        case "$part" in
          jar)    mkdir -p "$W/jar"; cp "$PROJ/target/GNSS_Rover_Base.jar" "$W/jar/" ;;
          ui)     mkdir -p "$W/ui"; cp "$PROJ/gnss/index.html" "$W/ui/"; cp -r "$PROJ/gnss/ui" "$W/ui/ui" ;;
          server) mkdir -p "$W/server"; cp "$PROJ/server.c" "$W/server/" ;;
          files)  cp -r "$PROJ/ota_parts/files" "$W/files" ;;
          linux)  cp -r "$PROJ/ota_parts/linux" "$W/linux"; HAS_LINUX=yes
                  for f in apply.sh verify.sh undo.sh files_touched.txt; do
                      [ -f "$W/linux/$f" ] || { echo "linux/$f missing"; exit 1; }; done
                  for f in apply.sh verify.sh undo.sh; do bash -n "$W/linux/$f"; done ;;
          serverconf) cp "$PROJ/ota_parts/server.conf" "$W/server.conf" ;;
          *) echo "unknown part $part"; exit 1 ;;
        esac
    done
    # Linux line endings for every text file
    find "$W" -type f \( -name '*.sh' -o -name '*.txt' -o -name '*.conf' -o -name '*.c' \) -exec sed -i 's/\r$//' {} +
    echo "$VER" > "$W/VERSION"
    (cd "$W" && find . -type f ! -name contents.txt | sed 's|^\./||' | sort | xargs -d '\n' sha256sum > contents.txt)
    D="$OUT/$VER/pilot"; mkdir -p "$D"
    PKG="gnss_update_$VER.tar.gz"
    tar --owner=0 --group=0 -czf "$D/$PKG" -C "$W" .
    rm -rf "$W"
    echo "$HAS_LINUX" > "$OUT/$VER/has_linux"
    manifest "$D" "$VER" pilot "$PKG" "$HAS_LINUX" no
    echo; echo "Upload these 3 files to FTP <folder>/pilot/ :"; ls -l "$D"
    ;;
promote)
    VER="$2"; S="$OUT/$VER/pilot"; D="$OUT/$VER/stable"
    [ -d "$S" ] || { echo "no pilot build for $VER"; exit 1; }
    HL=$(cat "$OUT/$VER/has_linux")
    echo "Did ALL pilot devices report result=OK for $VER ? (type YES)"; read -r a
    [ "$a" = YES ] || { echo "cancelled"; exit 1; }
    mkdir -p "$D"; cp "$S/gnss_update_$VER.tar.gz" "$D/"
    manifest "$D" "$VER" stable "gnss_update_$VER.tar.gz" "$HL" yes
    echo; echo "Upload these 3 files to FTP <folder>/stable/ :"; ls -l "$D"
    ;;
*) sed -n '2,25p' "$0" ;;
esac
