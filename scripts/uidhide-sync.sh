#!/system/bin/sh
# uidhide-sync: translate HMA / HMA-OSS hiding rules into
# (caller_uid, hidden_uid) pairs and push them to /proc/uidhide.
# Pure shell + awk, no other dependencies.
#
# Env overrides (mainly for testing):
#   UIDHIDE_CONFIG    config.json path (default: first existing candidate)
#   UIDHIDE_PACKAGES  packages.list path (default /data/system/packages.list)
#   UIDHIDE_PROC      proc file (default /proc/uidhide)
#   UIDHIDE_USERS     space-separated Android user ids (default: detect, else 0)
#
# Fail-safe: any parse/validation failure exits non-zero and leaves
# the currently active kernel rules untouched.

set -u
export PATH=/system/bin:/system/xbin:/data/adb/ksu/bin:/data/adb/magisk:$PATH

PROC=${UIDHIDE_PROC:-/proc/uidhide}
PACKAGES=${UIDHIDE_PACKAGES:-/data/system/packages.list}
CONFIG=${UIDHIDE_CONFIG:-}

if [ -z "$CONFIG" ]; then
    for cand in \
        /data/data/org.frknkrc44.hma_oss/files/config.json \
        /data/data/com.tsng.hidemyapplist/files/config.json \
        /data/data/dev.tsng.hidemyapplist/files/config.json \
        /data/misc/hide_my_applist_*/config.json \
        /data/user/0/org.frknkrc44.hma_oss/files/config.json \
        /data/user/0/com.tsng.hidemyapplist/files/config.json
    do
        if [ -f "$cand" ]; then
            CONFIG=$cand
            break
        fi
    done
fi

[ -n "$CONFIG" ] && [ -f "$CONFIG" ] || {
    echo "uidhide-sync: HMA config.json not found" >&2
    exit 1
}
[ -f "$PACKAGES" ] || {
    echo "uidhide-sync: $PACKAGES not found" >&2
    exit 1
}
[ -e "$PROC" ] || {
    echo "uidhide-sync: $PROC not present (kernel module not loaded)" >&2
    exit 1
}

USERS=${UIDHIDE_USERS:-}
if [ -z "$USERS" ]; then
    USERS=0
    for d in /data/system/users/[0-9]*; do
        [ -d "$d" ] || continue
        u=${d##*/}
        case " $USERS " in
            *" $u "*) ;;
            *) USERS="$USERS $u" ;;
        esac
    done
fi

TMP=$(mktemp -d 2>/dev/null) || TMP=$(mktemp -d /data/local/tmp/uidhide-sync.XXXXXX) || exit 1
trap 'rm -rf "$TMP"' EXIT INT TERM

# --- Stage 1: parse config.json into flat records ---------------------------
# HMA JsonConfig shape:
#   templates: { name: { isWhitelist, appList: [pkg...] } }
#   scope:     { pkg: { useWhitelist, excludeSystemApps,
#                       applyTemplates: [name...], extraAppList: [pkg...],
#                       extraOppositeAppList: [pkg...] } }
awk '
function fail(msg) { print "uidhide-sync: config parse error: " msg > "/dev/stderr"; exit 2 }
function tokenize(   i, c, s, esc) {
    ntok = 0
    i = 1
    while (i <= len) {
        c = substr(buf, i, 1)
        if (c == " " || c == "\t" || c == "\n" || c == "\r") { i++; continue }
        if (c == "{" || c == "}" || c == "[" || c == "]" || c == ":" || c == ",") {
            tok[++ntok] = c; typ[ntok] = "punct"; i++; continue
        }
        if (c == "\"") {
            s = ""; i++
            while (i <= len) {
                c = substr(buf, i, 1)
                if (c == "\\") {
                    esc = substr(buf, i + 1, 1)
                    if (esc == "u") { s = s substr(buf, i, 6); i += 6 }
                    else if (esc == "n") { s = s "\n"; i += 2 }
                    else if (esc == "t") { s = s "\t"; i += 2 }
                    else { s = s esc; i += 2 }
                } else if (c == "\"") { i++; break }
                else { s = s c; i++ }
            }
            tok[++ntok] = s; typ[ntok] = "str"; continue
        }
        # number / true / false / null
        s = ""
        while (i <= len && substr(buf, i, 1) ~ /[-0-9.eE+truefalsn]/) {
            s = s substr(buf, i, 1); i++
        }
        if (s == "") fail("unexpected character at offset " i)
        tok[++ntok] = s; typ[ntok] = "lit"
    }
}
function peek() { return tok[pos] }
function expect(t) { if (tok[pos] != t) fail("expected " t " got " tok[pos]); pos++ }
# ctx: root | templates | template:NAME | scope | app:PKG | other
function parse_value(ctx,   v) {
    if (peek() == "{") parse_obj(ctx)
    else if (peek() == "[") parse_arr(ctx)
    else { v = tok[pos++]; return v }
    return ""
}
function parse_arr(ctx,   v) {
    expect("[")
    if (peek() == "]") { pos++; return }
    while (1) {
        if (peek() == "{" || peek() == "[") parse_value("other")
        else {
            v = tok[pos++]
            if (ctx ~ /^tplapps:/) print "TA\t" substr(ctx, 9) "\t" v
            else if (ctx ~ /^apply:/) print "AT\t" substr(ctx, 7) "\t" v
            else if (ctx ~ /^extra:/) print "EXTRA\t" substr(ctx, 7) "\t" v
            else if (ctx ~ /^opp:/) print "OPP\t" substr(ctx, 5) "\t" v
            else if (ctx ~ /^presets:/) print "WARN\tpresets not supported, ignored for " substr(ctx, 9)
        }
        if (peek() == ",") { pos++; continue }
        expect("]")
        break
    }
}
function parse_obj(ctx,   key, subctx, v) {
    expect("{")
    if (peek() == "}") { pos++; return }
    while (1) {
        if (typ[pos] != "str") fail("object key is not a string")
        key = tok[pos++]
        expect(":")
        subctx = "other"
        if (ctx == "root" && key == "templates") subctx = "templates"
        else if (ctx == "root" && key == "scope") subctx = "scope"
        else if (ctx == "root" && key == "defaultConfig") print "WARN\tdefaultConfig not supported, ignored"
        else if (ctx == "templates") subctx = "template:" key
        else if (ctx == "scope") subctx = "app:" key
        else if (ctx ~ /^template:/ && key == "appList") subctx = "tplapps:" substr(ctx, 10)
        else if (ctx ~ /^app:/ && key == "applyTemplates") subctx = "apply:" substr(ctx, 5)
        else if (ctx ~ /^app:/ && key == "extraAppList") subctx = "extra:" substr(ctx, 5)
        else if (ctx ~ /^app:/ && key == "extraOppositeAppList") subctx = "opp:" substr(ctx, 5)
        else if (ctx ~ /^app:/ && key == "applyPresets") subctx = "presets:" substr(ctx, 5)

        if (peek() == "{" || peek() == "[") parse_value(subctx)
        else {
            v = tok[pos++]
            if (ctx ~ /^template:/ && key == "isWhitelist")
                print "T\t" substr(ctx, 10) "\t" (v == "true" ? 1 : 0)
            else if (ctx ~ /^app:/ && key == "useWhitelist")
                print "S\t" substr(ctx, 5) "\tuseWhitelist\t" (v == "true" ? 1 : 0)
            else if (ctx ~ /^app:/ && key == "excludeSystemApps")
                print "S\t" substr(ctx, 5) "\texcludeSystemApps\t" (v == "true" ? 1 : 0)
        }
        if (peek() == ",") { pos++; continue }
        expect("}")
        break
    }
}
{ buf = buf $0 "\n" }
END {
    len = length(buf)
    if (len == 0) fail("empty config")
    tokenize()
    pos = 1
    parse_value("root")
    if (pos <= ntok) fail("trailing data after JSON document")
}
' "$CONFIG" > "$TMP/records" || {
    echo "uidhide-sync: failed to parse $CONFIG, rules unchanged" >&2
    exit 1
}

grep '^WARN' "$TMP/records" | cut -f2- | while IFS= read -r w; do
    echo "uidhide-sync: warning: $w" >&2
done

# --- Stage 2: records + packages.list -> uid pairs --------------------------
awk -v users="$USERS" '
BEGIN { FS = "\t"; nu = split(users, user_list, " ") }
FNR == NR {
    # packages.list: pkg uid ... (space separated, unlike records)
    n = split($0, f, /[ \t]+/)
    if (n >= 2 && f[1] != "" && f[2] ~ /^[0-9]+$/) {
        uid_of[f[1]] = f[2]
        if (f[2] % 100000 >= 10000) all_apps[f[1]] = 1
    }
    next
}
$1 == "T"     { tpl_white[$2] = $3; tpl_seen[$2] = 1 }
$1 == "TA"    { tpl_apps[$2 SUBSEP $3] = 1 }
$1 == "S"     { scope_seen[$2] = 1; if ($3 == "useWhitelist") use_white[$2] = $4 }
$1 == "AT"    { scope_seen[$2] = 1; apply_tpl[$2 SUBSEP $3] = 1 }
$1 == "EXTRA" { scope_seen[$2] = 1; extra[$2 SUBSEP $3] = 1 }
$1 == "OPP"   { scope_seen[$2] = 1; opp[$2 SUBSEP $3] = 1 }
END {
    for (caller in scope_seen) {
        if (!(caller in uid_of)) continue
        delete hidden
        if (use_white[caller]) {
            # Whitelist: visible = extra + whitelist-template apps;
            # everything else (app uids) is hidden.
            for (pkg in all_apps) hidden[pkg] = 1
            for (k in extra) { split(k, p, SUBSEP); if (p[1] == caller) delete hidden[p[2]] }
            for (k in apply_tpl) {
                split(k, p, SUBSEP)
                if (p[1] != caller || !tpl_white[p[2]]) continue
                for (j in tpl_apps) {
                    split(j, q, SUBSEP)
                    if (q[1] == p[2]) delete hidden[q[2]]
                }
            }
            for (k in opp) { split(k, p, SUBSEP); if (p[1] == caller) hidden[p[2]] = 1 }
        } else {
            # Blacklist: hidden = extra + blacklist-template apps - opposite.
            for (k in extra) { split(k, p, SUBSEP); if (p[1] == caller) hidden[p[2]] = 1 }
            for (k in apply_tpl) {
                split(k, p, SUBSEP)
                if (p[1] != caller || tpl_white[p[2]]) continue
                for (j in tpl_apps) {
                    split(j, q, SUBSEP)
                    if (q[1] == p[2]) hidden[q[2]] = 1
                }
            }
            for (k in opp) { split(k, p, SUBSEP); if (p[1] == caller) delete hidden[p[2]] }
        }
        for (pkg in hidden) {
            if (!(pkg in uid_of) || pkg == caller) continue
            for (i = 1; i <= nu; i++) {
                cu = user_list[i] * 100000 + uid_of[caller]
                hu = user_list[i] * 100000 + uid_of[pkg]
                if (cu % 100000 >= 10000 && hu % 100000 >= 10000 && cu != hu)
                    print cu, hu
            }
        }
    }
}
' "$PACKAGES" "$TMP/records" | sort -u > "$TMP/pairs"

COUNT=$(wc -l < "$TMP/pairs" | tr -d ' ')
if [ "$COUNT" -gt 65536 ]; then
    echo "uidhide-sync: $COUNT rules exceeds kernel limit 65536, rules unchanged" >&2
    exit 1
fi
# Validate every pair is two plain numbers before touching the kernel.
if grep -qvE '^[0-9]+ [0-9]+$' "$TMP/pairs"; then
    echo "uidhide-sync: invalid rule generated, rules unchanged" >&2
    exit 1
fi

{
    echo begin
    cat "$TMP/pairs"
    echo commit
} > "$PROC" || {
    echo "uidhide-sync: writing $PROC failed" >&2
    exit 1
}

echo "uidhide-sync: pushed $COUNT rules from $CONFIG"
cat "$PROC" 2>/dev/null || true
