#!/system/bin/sh
# uidhide: re-sync once boot completes (packages/config settled by now).
MODDIR=${0%/*}
sh "$MODDIR/scripts/uidhide-load.sh" >> "$MODDIR/uidhide.log" 2>&1
