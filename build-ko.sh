#!/bin/sh
# Build one uidhide KO inside a DDK container (KERNEL_SRC set by image).
set -eu
KDIR=${KDIR:-${KERNEL_SRC:-}}
[ -n "$KDIR" ] || { echo "KDIR/KERNEL_SRC is not set" >&2; exit 1; }
KMI=${KMI:-unknown}
cd "$(dirname "$0")"
rm -f kernel/uidhide.ko kernel/uidhide.o kernel/uidhide.mod.o \
      kernel/uidhide.mod kernel/uidhide.mod.c kernel/Module.symvers \
      kernel/modules.order
make -C "$KDIR" M="$PWD/kernel" ARCH=arm64 LLVM=1 CONFIG_DEBUG_INFO_BTF_MODULES= modules
OUT=${OUT:-ko/uidhide-${KMI}-arm64.ko}
mkdir -p "$(dirname "$OUT")"
cp kernel/uidhide.ko "$OUT"
command -v llvm-strip >/dev/null 2>&1 && llvm-strip -d "$OUT" 2>/dev/null || true
echo "built: $OUT"
