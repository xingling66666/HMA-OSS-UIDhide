#!/bin/sh
# Package the merged module zip (HMA-OSS files + uidhide).
set -eu
cd "$(dirname "$0")"
OUT="dist/HMA-OSS-UIDhide.zip"
mkdir -p dist
rm -f "$OUT"
set -- ko/*.ko
[ -f "$1" ] || { echo "error: no KO in ko/; build via CI/DDK first" >&2; exit 1; }
zip -r -X "$OUT" \
    module.prop customize.sh customize.d action.sh uninstall.sh \
    service.sh boot-completed.sh hmaoss.sh update_desc.sh \
    classes.dex manager.apk packages zygisk META-INF \
    scripts ko README.md \
    -x 'customize.d/00-verify-resources.sh.orig' >/dev/null
echo "built: $OUT"
unzip -l "$OUT" | tail -5
