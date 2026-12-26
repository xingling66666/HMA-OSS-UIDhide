# uidhide (self-written kernel UID hiding) install segment.
# Runs after HMA's own segments; never aborts the HMA install itself:
# if the kernel side cannot work here, HMA still installs and only
# UID hiding stays inactive.

ui_print "- uidhide: kernel UID hiding"

if [ "$ARCH" != "arm64" ]; then
    ui_print "! uidhide: only arm64 is supported, skipping (arch=$ARCH)"
else
    REL=$(uname -r)
    AV=$(echo "$REL" | sed -n 's/^.*-android\([0-9][0-9]*\)-.*/\1/p')
    KMI="android${AV}-$(echo "$REL" | cut -d. -f1).$(echo "$REL" | cut -d. -f2)"
    if [ -f "$MODPATH/ko/uidhide-${KMI}-arm64.ko" ]; then
        ui_print "- uidhide: KMI $KMI supported"
    else
        ui_print "! uidhide: no KO for KMI $KMI (kernel $REL)"
        ui_print "! uidhide: UID hiding will be inactive on this kernel"
    fi
    set_perm_recursive "$MODPATH/ko" 0 0 0755 0644
    set_perm_recursive "$MODPATH/scripts" 0 0 0755 0755
    set_perm "$MODPATH/service.sh" 0 0 0755
    set_perm "$MODPATH/boot-completed.sh" 0 0 0755
fi
