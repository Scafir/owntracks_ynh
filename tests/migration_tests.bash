#!/bin/bash
#
# Synthetic migration tests for owntracks_migrate_legacy_env (see
# scripts/_common.sh) and the systemd semantics of the migrated file.
#
# Run from the repository root: tests/migration_tests.bash
# Requires python3; the systemd check additionally requires a user systemd
# session (skipped with a notice otherwise).

set -u

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d /tmp/opencode/owntracks-migration-tests.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT

pass=0
fail=0

ok() { echo "PASS: $1"; pass=$((pass + 1)); }
ko() { echo "FAIL: $1"; fail=$((fail + 1)); }

# _common.sh expands app-path variables at source time; provide dummies.
install_dir="${install_dir:-/tmp/owntracks-test-install}"
app="${app:-owntracks}"
data_dir="${data_dir:-/tmp/owntracks-test-data}"
user="${user:-}"
domain="${domain:-example.tld}"
path="${path:-/owntracks}"

# shellcheck disable=SC1091
source "$REPO_ROOT/scripts/_common.sh"

MIGRATE=owntracks_migrate_legacy_env

# --- fixture: a realistic legacy .env (upstream 2.15.3~ynh2 template with
# --- an admin-configured broker, including indentation; real data root) -----
make_legacy_env() {
    cat > "$1" <<'EOF'
# ---------------------- #
# RECORDER CONFIGURATION #
# ---------------------- #

OTR_STORAGEDIR=/home/yunohost.app/owntracks
OTR_SERVERLABEL=OwnTrack

# MQTT
  OTR_HOST=broker.example.tld
  OTR_PORT = 8883
  OTR_USER=owntracks
  OTR_PASS="s3cr3t pass"
  OTR_CLIENTID=owntracks-nas
  OTR_QOS=2
  OTR_TOPICS=owntracks/#
#OTR_CAFILE=/etc/ssl/certs/ca-certificates.crt

# REVERSE PROXY
OTR_HTTPHOST=127.0.0.1
OTR_HTTPPORT=12345
OTR_HTTPPREFIX=https://nas.example.tld/owntracks/recorder
EOF
}

# --- 1. normal migration ----------------------------------------------------
dst="$TMP/case1/broker.env"
mkdir -p "$TMP/case1"
make_legacy_env "$TMP/case1/.env"
if "$MIGRATE" "$TMP/case1/.env" "$dst" \
    && [ -f "$dst" ] \
    && [ "$(stat -c %a "$dst")" = 600 ]; then
    ok "migration creates a 0600 destination"
else
    ko "migration creates a 0600 destination"
fi

assert_in() { # assert_in <description> <needle> <file>
    if grep -qF -- "$2" "$3"; then ok "$1"; else ko "$1"; fi
}
assert_not_in() {
    if ! grep -qF -- "$2" "$3"; then ok "$1"; else ko "$1"; fi
}

assert_in "active MQTT keys migrated"            'OTR_HOST=broker.example.tld' "$dst"
assert_in "indented assignment preserved"        '  OTR_HOST=broker.example.tld' "$dst"
assert_in "spacing around = preserved"           'OTR_PORT = 8883' "$dst"
assert_in "quoted value preserved verbatim"      'OTR_PASS="s3cr3t pass"' "$dst"
assert_in "OTR_CLIENTID included (upstream key)" 'OTR_CLIENTID=owntracks-nas' "$dst"
assert_not_in "commented key not migrated"       'OTR_CAFILE' "$dst"
assert_not_in "OTR_STORAGEDIR not migrated"      'OTR_STORAGEDIR' "$dst"
assert_not_in "HTTP keys not migrated"           'OTR_HTTP' "$dst"

# key ordering follows the source file
if [ "$(grep -c 'OTR_' "$dst")" -eq 7 ]; then
    ok "exactly the active MQTT assignments migrated"
else
    ko "exactly the active MQTT assignments migrated"
fi

# --- 2. symlink rejected without reading or replacing its target ------------
mkdir -p "$TMP/case2"
TARGET="$TMP/case2/target.env"
printf 'OTR_PASS=secret-in-target\n' > "$TARGET"
ln -s "$TARGET" "$TMP/case2/.env"
if "$MIGRATE" "$TMP/case2/.env" "$TMP/case2/broker.env" 2>/dev/null; then
    ko "symlinked .env is rejected"
else
    ok "symlinked .env is rejected"
fi
if [ ! -e "$TMP/case2/broker.env" ] && [ "$(cat "$TARGET")" = 'OTR_PASS=secret-in-target' ]; then
    ok "symlink target untouched and not leaked into destination"
else
    ko "symlink target untouched and not leaked into destination"
fi

# --- 3. FIFO rejected without blocking --------------------------------------
# The function must be exported so that `timeout` really executes it: the
# expected rejection code is 4 (fstat: not a regular file). A hang surfaces
# as exit code 124 (timeout) and must fail this test.
mkdir -p "$TMP/case3"
mkfifo "$TMP/case3/.env"
export -f owntracks_migrate_legacy_env
rc=0
timeout 5 bash -c 'owntracks_migrate_legacy_env "$1" "$2"' _ "$TMP/case3/.env" "$TMP/case3/broker.env" 2>/dev/null || rc=$?
if [ "$rc" -eq 4 ]; then
    ok "FIFO .env is rejected with the expected code (4), without blocking"
elif [ "$rc" -eq 124 ]; then
    ko "FIFO .env is rejected with the expected code (4), without blocking (hangs!)"
else
    ko "FIFO .env is rejected with the expected code (4), without blocking (rc=$rc)"
fi

# --- 4. existing destination is never overwritten ---------------------------
mkdir -p "$TMP/case4"
make_legacy_env "$TMP/case4/.env"
printf 'OTR_HOST=admin-configured\n' > "$TMP/case4/broker.env"
before="$(cat "$TMP/case4/broker.env")"
if "$MIGRATE" "$TMP/case4/.env" "$TMP/case4/broker.env" 2>/dev/null; then
    ko "existing destination is never overwritten"
else
    ok "existing destination is never overwritten"
fi
if [ "$(cat "$TMP/case4/broker.env")" = "$before" ]; then
    ok "existing destination content unchanged"
else
    ko "existing destination content unchanged"
fi

# --- 5. no active MQTT settings -> no destination, clean exit ---------------
mkdir -p "$TMP/case5"
cat > "$TMP/case5/.env" <<'EOF'
OTR_STORAGEDIR=/home/yunohost.app/owntracks/store
OTR_HTTPHOST=127.0.0.1
EOF
if "$MIGRATE" "$TMP/case5/.env" "$TMP/case5/broker.env" 2>/dev/null \
    && [ ! -e "$TMP/case5/broker.env" ]; then
    ok "inactive MQTT settings: no migration, no destination"
else
    ko "inactive MQTT settings: no migration, no destination"
fi

# --- 6. migrated file has correct systemd EnvironmentFile semantics ---------
if systemctl --user status >/dev/null 2>&1; then
    out="$(systemd-run --user --pipe --quiet --wait \
        --property=EnvironmentFile="$dst" --property=Type=oneshot \
        -- /bin/sh -c 'echo "PORT=[$OTR_PORT] HOST=[$OTR_HOST] PASS=[$OTR_PASS] ID=[$OTR_CLIENTID]"' \
        2>/dev/null | tail -1)"
    case "$out" in
        'PORT=[8883] HOST=[broker.example.tld] PASS=[s3cr3t pass] ID=[owntracks-nas]')
            ok "migrated file yields correct values through systemd (indentation/quotes honored)" ;;
        *)
            ko "migrated file yields correct values through systemd (got: $out)" ;;
    esac
else
    echo "SKIP: systemd semantics check (no user systemd session)"
fi

# --- 7. migrated file never contains non-MQTT or arbitrary variables --------
mkdir -p "$TMP/case7"
cat > "$TMP/case7/.env" <<'EOF'
OTR_HOST=h
EVIL=$(rm -rf /)
OTHER=1
  OTR_TOPICS=owntracks/#
EOF
if "$MIGRATE" "$TMP/case7/.env" "$TMP/case7/broker.env" 2>/dev/null; then
    if grep -qE 'EVIL|OTHER' "$TMP/case7/broker.env"; then
        ko "arbitrary variables are never migrated"
    else
        ok "arbitrary variables are never migrated"
    fi
else
    ko "arbitrary variables are never migrated (migration failed unexpectedly)"
fi

# --- 8. explicit non-default OTR_STORAGEDIR is captured and preserved -------
# A legacy install whose .env pointed STORAGEDIR at an explicit tree (e.g. an
# .../store subdir used historically) must keep using that tree after the
# .env is regenerated: history is never moved or shadowed.
capture_and_apply() { # <legacy .env> -> new .env with default, then apply
    local src="$1"
    rm -f "$TMP/st.capture"
    printf 'OTR_STORAGEDIR=%s\n' "$data_dir" > "$TMP/st.new.env"
    owntracks_capture_storagedir "$src" "$TMP/st.capture"
    if [ -s "$TMP/st.capture" ]; then
        owntracks_apply_storagedir "$TMP/st.capture" "$TMP/st.new.env"
    fi
}

mkdir -p "$TMP/case8"
cat > "$TMP/case8/.env" <<'EOF'
OTR_STORAGEDIR=/home/yunohost.app/owntracks/store
EOF
if capture_and_apply "$TMP/case8/.env" \
    && [ "$(grep -c OTR_STORAGEDIR "$TMP/st.new.env")" -eq 1 ] \
    && grep -qF 'OTR_STORAGEDIR=/home/yunohost.app/owntracks/store' "$TMP/st.new.env"; then
    ok "explicit non-default storagedir preserved (single occurrence)"
else
    ko "explicit non-default storagedir preserved (single occurrence)"
fi

mkdir -p "$TMP/case9"
printf 'OTR_STORAGEDIR=%s\n' "$data_dir" > "$TMP/case9/.env"
if capture_and_apply "$TMP/case9/.env" \
    && [ "$(grep -c OTR_STORAGEDIR "$TMP/st.new.env")" -eq 1 ] \
    && grep -qF "OTR_STORAGEDIR=$data_dir" "$TMP/st.new.env"; then
    ok "default storagedir is a no-op (ordinary data root kept)"
else
    ko "default storagedir is a no-op (ordinary data root kept)"
fi

mkdir -p "$TMP/case10"
printf 'OTR_HTTPHOST=127.0.0.1\n' > "$TMP/case10/.env"
if capture_and_apply "$TMP/case10/.env" \
    && [ "$(grep -c OTR_STORAGEDIR "$TMP/st.new.env")" -eq 1 ] \
    && grep -qF "OTR_STORAGEDIR=$data_dir" "$TMP/st.new.env"; then
    ok "missing storagedir is a no-op"
else
    ko "missing storagedir is a no-op"
fi

mkdir -p "$TMP/case11"
printf 'OTR_STORAGEDIR=/elsewhere\n' > "$TMP/case11/target"
ln -s "$TMP/case11/target" "$TMP/case11/.env"
owntracks_capture_storagedir "$TMP/case11/.env" "$TMP/case11/capture" 2>/dev/null
if [ $? -ne 0 ] && [ ! -s "$TMP/case11/capture" ] && [ "$(cat "$TMP/case11/target")" = 'OTR_STORAGEDIR=/elsewhere' ]; then
    ok "storagedir capture rejects symlinks without reading the target"
else
    ko "storagedir capture rejects symlinks without reading the target"
fi

# --- 12. apply rejects a symlinked destination without touching the target --
export -f owntracks_apply_storagedir
mkdir -p "$TMP/case12"
printf 'OTR_STORAGEDIR=/elsewhere\n' > "$TMP/case12/capture"
printf 'target-content' > "$TMP/case12/target"
ln -s "$TMP/case12/target" "$TMP/case12/.env"
rc=0
timeout 5 bash -c 'owntracks_apply_storagedir "$1" "$2"' _ "$TMP/case12/capture" "$TMP/case12/.env" 2>/dev/null || rc=$?
if [ "$rc" -eq 3 ] && [ "$(cat "$TMP/case12/target")" = 'target-content' ]; then
    ok "apply rejects symlinked destinations (rc 3) without touching the target"
else
    ko "apply rejects symlinked destinations (rc 3) without touching the target (rc=$rc)"
fi

# --- 13. apply rejects a FIFO destination without blocking (rc 4) -----------
mkdir -p "$TMP/case13"
mkfifo "$TMP/case13/.env"
printf 'OTR_STORAGEDIR=/elsewhere\n' > "$TMP/case13/capture"
rc=0
timeout 5 bash -c 'owntracks_apply_storagedir "$1" "$2"' _ "$TMP/case13/capture" "$TMP/case13/.env" 2>/dev/null || rc=$?
if [ "$rc" -eq 4 ]; then
    ok "apply rejects FIFO destinations with the expected code (4), without blocking"
elif [ "$rc" -eq 124 ]; then
    ko "apply rejects FIFO destinations with the expected code (4), without blocking (hangs!)"
else
    ko "apply rejects FIFO destinations with the expected code (4), without blocking (rc=$rc)"
fi

# --- 14. apply preserves destination mode and ownership ---------------------
mkdir -p "$TMP/case14"
printf 'OTR_STORAGEDIR=%s\n' "$data_dir" > "$TMP/case14/.env"
chmod 640 "$TMP/case14/.env"
printf 'OTR_STORAGEDIR=/elsewhere\n' > "$TMP/case14/capture"
if owntracks_apply_storagedir "$TMP/case14/capture" "$TMP/case14/.env" \
    && [ "$(stat -c %a "$TMP/case14/.env")" = 640 ] \
    && [ "$(stat -c %u "$TMP/case14/.env")" = "$(id -u)" ]; then
    ok "apply preserves destination mode and ownership"
else
    ko "apply preserves destination mode and ownership"
fi

# --- 15. the last OTR_STORAGEDIR assignment wins ----------------------------
mkdir -p "$TMP/case15"
printf 'OTR_STORAGEDIR=/custom\nOTR_STORAGEDIR=%s\n' "$data_dir" > "$TMP/case15/.env"
rm -f "$TMP/case15/capture"
owntracks_capture_storagedir "$TMP/case15/.env" "$TMP/case15/capture"
if [ ! -s "$TMP/case15/capture" ]; then
    ok "custom followed by default: the default (last) wins, nothing captured"
else
    ko "custom followed by default: the default (last) wins, nothing captured"
fi

printf 'OTR_STORAGEDIR=/custom\nOTR_STORAGEDIR=\n' > "$TMP/case15/.env"
rm -f "$TMP/case15/capture"
owntracks_capture_storagedir "$TMP/case15/.env" "$TMP/case15/capture"
if [ ! -s "$TMP/case15/capture" ]; then
    ok "custom followed by empty: nothing captured (no shadowing either way)"
else
    ko "custom followed by empty: nothing captured (no shadowing either way)"
fi

printf 'OTR_STORAGEDIR=%s\nOTR_STORAGEDIR=/custom\n' "$data_dir" > "$TMP/case15/.env"
rm -f "$TMP/case15/capture"
owntracks_capture_storagedir "$TMP/case15/.env" "$TMP/case15/capture"
if [ -s "$TMP/case15/capture" ] && grep -qF 'OTR_STORAGEDIR=/custom' "$TMP/case15/capture"; then
    ok "default followed by custom: the custom (last) wins"
else
    ko "default followed by custom: the custom (last) wins"
fi

# --- 17. apply replaces the FULL assignment line (exact-line regression) ----
mkdir -p "$TMP/case17"
# Nonempty generated default in the destination; the whole line must become
# the custom one — not the custom value spliced after the matched prefix.
printf 'OTR_STORAGEDIR=%s\n' "$data_dir" > "$TMP/case17/.env"
printf 'OTR_STORAGEDIR=/mnt/hist\n' > "$TMP/case17/capture"
if owntracks_apply_storagedir "$TMP/case17/capture" "$TMP/case17/.env" \
    && printf 'OTR_STORAGEDIR=/mnt/hist\n' > "$TMP/case17/expected" \
    && cmp -s "$TMP/case17/.env" "$TMP/case17/expected"; then
    ok "apply replaces the full assignment line (no spliced default remainder)"
else
    ko "apply replaces the full assignment line (no spliced default remainder)"
fi

# ... and a mid-file assignment is replaced exactly, leaving neighbors intact.
printf '# comment\nOTR_HTTPHOST=127.0.0.1\nOTR_STORAGEDIR=%s\nOTR_HTTPPORT=8080\n' "$data_dir" > "$TMP/case17/.env2"
printf '# comment\nOTR_HTTPHOST=127.0.0.1\nOTR_STORAGEDIR=/mnt/hist\nOTR_HTTPPORT=8080\n' > "$TMP/case17/expected2"
if owntracks_apply_storagedir "$TMP/case17/capture" "$TMP/case17/.env2" \
    && cmp -s "$TMP/case17/.env2" "$TMP/case17/expected2"; then
    ok "mid-file assignment replaced exactly with neighbors intact"
else
    ko "mid-file assignment replaced exactly with neighbors intact"
fi

# --- 16. quoted paths --------------------------------------------------------
mkdir -p "$TMP/case16"
printf 'OTR_STORAGEDIR="/mnt/history with space"\n' > "$TMP/case16/.env"
rm -f "$TMP/case16/capture"
owntracks_capture_storagedir "$TMP/case16/.env" "$TMP/case16/capture"
if [ -s "$TMP/case16/capture" ] \
    && grep -qF 'OTR_STORAGEDIR="/mnt/history with space"' "$TMP/case16/capture"; then
    ok "quoted custom path captured verbatim"
else
    ko "quoted custom path captured verbatim"
fi

printf 'OTR_STORAGEDIR="%s"\n' "$data_dir" > "$TMP/case16/.env"
rm -f "$TMP/case16/capture"
owntracks_capture_storagedir "$TMP/case16/.env" "$TMP/case16/capture"
if [ ! -s "$TMP/case16/capture" ]; then
    ok "quoted default path is a no-op"
else
    ko "quoted default path is a no-op"
fi

# --- 18. capture/apply retry safety ------------------------------------------
# A leftover capture (previous apply failed or run interrupted) must never
# block a retry, must be updated when a newer custom setting exists, and
# must be preserved when the fresh capture is empty (the .env may already
# have been regenerated to the default by the failed run).
mkdir -p "$TMP/case18"
printf 'OTR_STORAGEDIR=/old/custom\n' > "$TMP/case18/.storagedir"
printf 'OTR_STORAGEDIR=/new/custom\n' > "$TMP/case18/.env"
owntracks_capture_storagedir "$TMP/case18/.env" "$TMP/case18/.storagedir"
if grep -qF 'OTR_STORAGEDIR=/new/custom' "$TMP/case18/.storagedir"; then
    ok "capture overwrites a stale capture with a newer custom setting"
else
    ko "capture overwrites a stale capture with a newer custom setting"
fi

printf 'OTR_STORAGEDIR=%s\n' "$data_dir" > "$TMP/case18/.env"   # failed run left default
owntracks_capture_storagedir "$TMP/case18/.env" "$TMP/case18/.storagedir"
if grep -qF 'OTR_STORAGEDIR=/new/custom' "$TMP/case18/.storagedir"; then
    ok "empty fresh capture preserves the pending custom setting (retry-safe)"
else
    ko "empty fresh capture preserves the pending custom setting (retry-safe)"
fi

# ... and the pending custom is applied to the regenerated .env on retry.
printf 'OTR_STORAGEDIR=%s\n' "$data_dir" > "$TMP/case18/.env"
if owntracks_apply_storagedir "$TMP/case18/.storagedir" "$TMP/case18/.env" \
    && [ "$(grep -c OTR_STORAGEDIR "$TMP/case18/.env")" -eq 1 ] \
    && grep -qF 'OTR_STORAGEDIR=/new/custom' "$TMP/case18/.env"; then
    ok "retry applies the pending custom setting to the regenerated .env"
else
    ko "retry applies the pending custom setting to the regenerated .env"
fi

# ... a tampered/invalid capture is rejected without touching .env.
printf 'EVIL=1\n' > "$TMP/case18/.storagedir"
cp "$TMP/case18/.env" "$TMP/case18/.env.before"
if owntracks_apply_storagedir "$TMP/case18/.storagedir" "$TMP/case18/.env" 2>/dev/null; then
    ko "invalid capture content is rejected"
elif ! cmp -s "$TMP/case18/.env" "$TMP/case18/.env.before"; then
    ko "invalid capture content is rejected (destination modified!)"
else
    ok "invalid capture content is rejected"
fi

echo
if [ "$fail" -eq 0 ]; then
    echo "All migration tests passed ($pass checks)."
    exit 0
else
    echo "$fail migration test(s) failed ($pass passed)."
    exit 1
fi
