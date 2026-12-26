#!/system/bin/sh
# uidhide: load kernel module + sync HMA rules (late_start service).
MODDIR=${0%/*}
(
    # Wait for /data to be usable, then load and sync.
    i=0
    while [ $i -lt 30 ]; do
        [ -f /data/system/packages.list ] && break
        sleep 2
        i=$((i + 1))
    done
    sh "$MODDIR/scripts/uidhide-load.sh" >> "$MODDIR/uidhide.log" 2>&1
) &
