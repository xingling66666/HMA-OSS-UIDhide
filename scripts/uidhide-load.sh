#!/system/bin/sh
# Load the uidhide kernel module for this device's KMI, then sync rules.
# Safe to run repeatedly: already-loaded is a no-op besides re-syncing.
MODDIR=${0%/*}
MODDIR=${MODDIR%/*}
[ -d "$MODDIR/ko" ] || MODDIR=/data/adb/modules/hma_oss_zygisk
export PATH=/system/bin:/system/xbin:/data/adb/ksu/bin:/data/adb/magisk:/data/adb/ap/bin:$PATH

[ -f "$MODDIR/disable" ] && exit 0
[ -f "$MODDIR/remove" ] && exit 0

if ! grep -q '^uidhide ' /proc/modules 2>/dev/null; then
    REL=$(uname -r)
    AV=$(echo "$REL" | sed -n 's/^.*-android\([0-9][0-9]*\)-.*/\1/p')
    KMI="android${AV}-$(echo "$REL" | cut -d. -f1).$(echo "$REL" | cut -d. -f2)"
    KO="$MODDIR/ko/uidhide-${KMI}-arm64.ko"
    if [ ! -f "$KO" ]; then
        echo "uidhide: no KO for KMI $KMI (kernel $REL), UID hiding inactive" >&2
        exit 1
    fi
    BB=
    for cand in /data/adb/ksu/bin/busybox /data/adb/magisk/busybox /data/adb/ap/bin/busybox; do
        [ -x "$cand" ] && BB=$cand && break
    done
    if [ -n "$BB" ]; then
        "$BB" insmod "$KO" || { echo "uidhide: insmod $KO failed" >&2; exit 1; }
    else
        insmod "$KO" || { echo "uidhide: insmod $KO failed" >&2; exit 1; }
    fi
    echo "uidhide: loaded $KO"
fi

# Give HMA a moment to write its config on first boot, then sync.
sh "$MODDIR/scripts/uidhide-sync.sh"
