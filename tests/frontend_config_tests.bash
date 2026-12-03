#!/bin/bash
#
# Synthetic tests for the frontend config preservation logic (see
# owntracks_render_frontend_config / owntracks_update_frontend_config in
# scripts/_common.sh). yunohost helpers are stubbed; the comparison, backup
# and regeneration decision are exercised for real.
#
# Run from the repository root: tests/frontend_config_tests.bash

set -u

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d /tmp/opencode/owntracks-frontend-tests.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT

pass=0
fail=0
ok() { echo "PASS: $1"; pass=$((pass + 1)); }
ko() { echo "FAIL: $1"; fail=$((fail + 1)); }

install_dir="$TMP/install"
app="owntracks"
data_dir="$TMP/data"
user="alice"
domain="nas.example.tld"
path="/owntracks"
YNH_APP_BASEDIR="$REPO_ROOT"

# Stub the two helpers used by owntracks_update_frontend_config. The config
# stub renders through owntracks_render_frontend_config, whose output
# equivalence to ynh_config_add is exactly what tests 1-2 pin down.
ynh_config_add() { # --template=<name> --destination=<file>
    local template="" destination=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --template=*) template="${1#--template=}" ;;
            --destination=*) destination="${1#--destination=}" ;;
        esac
        shift
    done
    if [ "$template" = "config.example.js" ]; then
        owntracks_render_frontend_config current > "$destination"
    else
        cp "$YNH_APP_BASEDIR/conf/$template" "$destination"
    fi
}
ynh_print_warn() { WARNINGS+=("$*"); if [ -n "${WARNFILE:-}" ]; then printf '%s\n' "$*" >> "$WARNFILE"; fi; }
ynh_safe_rm() { rm -f -- "$@"; }

# shellcheck disable=SC1091
source "$REPO_ROOT/scripts/_common.sh"

# Point the root-controlled directory at a test location (non-root runner).
recorder_broker_dir="$TMP/rootetc"
recorder_broker_env="$recorder_broker_dir/broker.env"
mkdir -p "$recorder_broker_dir"

# --- 1. legacy rendering matches what 2.15.3~ynh2 actually deployed --------
# (including its double-slash regression: basePath "/__PATH__" rendered with
# path="/owntracks" gives "//owntracks")
expected_legacy='// Here you can overwite the default configuration values
window.owntracks = window.owntracks || {};
window.owntracks.config = {
    api: {
        baseUrl: "https://nas.example.tld//owntracks/recorder/",
    },
    router: {
        basePath: "//owntracks",
    },
    selectedUser: "owntracks",
};'
if [ "$(owntracks_render_frontend_config legacy)" = "$expected_legacy" ]; then
    ok "legacy rendering reproduces the deployed 2.15.3~ynh2 config"
else
    ko "legacy rendering reproduces the deployed 2.15.3~ynh2 config"
fi

# --- 2. current rendering: new template values, selected user --------------
rendered="$(owntracks_render_frontend_config current)"
if grep -qF 'baseUrl: "https://nas.example.tld/owntracks/recorder/"' <<<"$rendered" \
    && grep -qF 'basePath: "/owntracks"' <<<"$rendered" \
    && grep -qF 'selectedUser: "alice"' <<<"$rendered" \
    && ! grep -q '__PATH__\|__DOMAIN__\|__FRONTEND_USER__\|__APP__' <<<"$rendered"; then
    ok "current rendering uses the selected user and correct URL"
else
    ko "current rendering uses the selected user and correct URL"
fi

# --- 3. uncustomized legacy config: regenerated, no backup ------------------
mkdir -p "$install_dir/www/config"
owntracks_render_frontend_config legacy > "$install_dir/www/config/config.js"
WARNINGS=()
owntracks_update_frontend_config
if [ ! -e "$install_dir/config.js.customized.bak" ] \
    && [ "$(cat "$install_dir/www/config/config.js")" = "$(owntracks_render_frontend_config current)" ]; then
    ok "uncustomized legacy config is regenerated without a backup"
else
    ko "uncustomized legacy config is regenerated without a backup"
fi

# --- 4. customized config: backed up securely, URL still regenerated --------
cat > "$install_dir/www/config/config.js" <<'EOF'
window.owntracks = window.owntracks || {};
window.owntracks.config = {
    api: { baseUrl: "https://nas.example.tld/owntracks/recorder/" },
    router: { basePath: "/owntracks" },
    selectedUser: "alice",
    map: { tileServer: "https://tiles.example.tld/{z}/{x}/{y}.png" },
};
EOF
WARNINGS=()
owntracks_update_frontend_config
if [ -f "$recorder_broker_dir/config.js.customized.bak" ] \
    && [ "$(stat -c %a "$recorder_broker_dir/config.js.customized.bak")" = 600 ] \
    && grep -q "tileServer" "$recorder_broker_dir/config.js.customized.bak" \
    && [ "$(cat "$install_dir/www/config/config.js")" = "$(owntracks_render_frontend_config current)" ] \
    && [ "${#WARNINGS[@]}" -ge 1 ]; then
    ok "customized config backed up (0600, root-controlled dir) and regeneration warned"
else
    ko "customized config backed up (0600, root-controlled dir) and regeneration warned"
fi
if [ "$(find "$install_dir" -maxdepth 1 -name '*.bak' -o -maxdepth 1 -name '.config.js.bak*' | wc -l)" -eq 0 ]; then
    ok "no backup or temp artifacts are written into the app-writable install dir"
else
    ko "no backup or temp artifacts are written into the app-writable install dir"
fi

# --- 4b. oversized customized config: helper fails closed, nothing touched --
{
    printf 'window.owntracks = window.owntracks || {};\n'
    head -c 70000 /dev/zero | tr '\0' 'a'
    printf '\n'
} > "$install_dir/www/config/config.js"
WARNINGS=()
rc=0
owntracks_update_frontend_config || rc=$?
if [ "$rc" -ne 0 ] && [ "${#WARNINGS[@]}" -ge 1 ] \
    && [ "$(ls "$recorder_broker_dir"/config.js.customized.bak* 2>/dev/null | wc -l)" -eq 1 ] \
    && [ "$(stat -c %s "$install_dir/www/config/config.js")" -gt 65536 ]; then
    ok "oversized customized config: helper fails closed (no backup, nothing regenerated)"
else
    ko "oversized customized config: helper fails closed (no backup, nothing regenerated)"
fi
# The caller decides what happens next (change_url aborts); simulate a
# recovery so the following tests start from a generated config.
owntracks_render_frontend_config current > "$install_dir/www/config/config.js"
chmod 640 "$install_dir/www/config/config.js"

# --- 4c. generated config.js is www-readable (guest regression) -------------
# ynh_config_add leaves the file app:app 0640, which nginx (www-data) cannot
# read (403 on /config/config.js). The helper must make it group-readable
# (root also sets the www-data group; ownership assertions are covered by
# the static checks since this suite runs unprivileged).
if [ "$(stat -c %a "$install_dir/www/config/config.js")" = 640 ]; then
    ok "generated frontend config mode is 0640 (group www-data readable)"
else
    ko "generated frontend config mode is 0640 (group www-data readable)"
fi

# --- 4c2. admin override file (when present) is made www-readable ----------
printf '// override\n' > "$install_dir/www/config/config.local.js"
chmod 600 "$install_dir/www/config/config.local.js"
owntracks_update_frontend_config
if [ "$(stat -c %a "$install_dir/www/config/config.local.js")" = 640 ]; then
    ok "config.local.js (when present) is made group-readable (0640)"
else
    ko "config.local.js (when present) is made group-readable (0640)"
fi
rm -f "$install_dir/www/config/config.local.js"
WARNINGS=()
owntracks_update_frontend_config
if [ "$(ls "$recorder_broker_dir"/config.js.customized.bak* 2>/dev/null | wc -l)" -eq 1 ] \
    && [ "${#WARNINGS[@]}" -eq 0 ]; then
    ok "already-generated config is not flagged as customized again"
else
    ko "already-generated config is not flagged as customized again"
fi

# --- 5. generated config on re-upgrade: no spurious backup ------------------
WARNINGS=()
owntracks_update_frontend_config
if [ "$(ls "$recorder_broker_dir"/config.js.customized.bak* 2>/dev/null | wc -l)" -eq 1 ] \
    && [ "${#WARNINGS[@]}" -eq 0 ]; then
    ok "already-generated config is not flagged as customized again"
else
    ko "already-generated config is not flagged as customized again"
fi

# --- 4d. render failure: fail closed, config untouched ----------------------
# A failed render must abort the helper with non-zero status (the sentinel
# warning is emitted) and leave the deployed configuration exactly as it
# was (no empty config.js install). The function is called directly with
# `if` semantics — no subshell that could mask a not-exported helper.
mkdir -p "$install_dir/www/config"
owntracks_render_frontend_config current > "$install_dir/www/config/config.js"
chmod 640 "$install_dir/www/config/config.js"
rm -f "$recorder_broker_dir"/config.js.customized.bak*
WARNINGS=()
rc=0
YNH_APP_BASEDIR="$TMP/no-conf-dir" owntracks_update_frontend_config || rc=$?
sentinel=0
for w in ${WARNINGS[@]+"${WARNINGS[@]}"}; do
    case "$w" in *"could not be rendered"*) sentinel=1 ;; esac
done
if [ "$rc" -ne 0 ] \
    && [ "$(cat "$install_dir/www/config/config.js")" = "$(owntracks_render_frontend_config current)" ] \
    && [ "$sentinel" -eq 1 ] \
    && [ "$(ls "$recorder_broker_dir"/config.js.customized.bak* 2>/dev/null | wc -l)" -eq 0 ]; then
    ok "render failure fails closed (non-zero, sentinel warning, deployed config untouched)"
else
    ko "render failure fails closed (non-zero, sentinel warning, deployed config untouched) (rc=$rc)"
fi

# --- 4e. backup mv failure: fail closed via targeted injected mv ------------
# The mv failure is injected ONLY for the snapshot→backup move: a subshell
# defines an mv function that fails exactly when the destination is the
# customized-config backup, so the render succeeds and the failure surfaces
# at the backup step itself. Assertions: non-zero rc, the backup-specific
# sentinel warning, the deployed config unchanged, the state snapshot
# preserved (it may be the only copy) and no render temporary left over.
rc=0
state_snap="$recorder_broker_dir/.config.js.mv-fail"
rm -f "$recorder_broker_dir"/config.js.customized.bak* \
      "$recorder_broker_dir"/.config.js.render.* 2>/dev/null
printf 'window.owntracks = window.owntracks || {};\n// customized\n' > "$state_snap"
owntracks_render_frontend_config current > "$install_dir/www/config/config.js"
WARNFILE="$TMP/4e-warnings.warnings"
rm -f "$WARNFILE"
export -f owntracks_update_frontend_config owntracks_render_frontend_config \
    owntracks_safe_copy_to_etc owntracks_install_rendered_frontend_config \
    owntracks_fix_frontend_local_override ynh_print_warn ynh_safe_rm
export YNH_APP_BASEDIR install_dir recorder_broker_dir app path domain user \
    frontend_user WARNFILE
timeout 10 bash -c '
    mv() {
        if [ "${3##*/}" = config.js.customized.bak ]; then
            return 1
        fi
        command mv "$@"
    }
    owntracks_update_frontend_config "$1"
' bash "$state_snap" 2>/dev/null || rc=$?
sentinel=0
[ -s "$WARNFILE" ] && grep -qF 'backup failed' "$WARNFILE" && sentinel=1
if [ "$rc" -ne 0 ] && [ "$sentinel" -eq 1 ] \
    && grep -qF 'customized' "$state_snap" \
    && [ "$(cat "$install_dir/www/config/config.js")" = "$(owntracks_render_frontend_config current)" ] \
    && [ "$(find "$recorder_broker_dir" -name '.config.js.render.*' | wc -l)" -eq 0 ] \
    && [ ! -e "$recorder_broker_dir/config.js.customized.bak" ]; then
    ok "backup mv failure fails closed: sentinel warning, config and snapshot preserved, no render temp"
else
    ko "backup mv failure fails closed: sentinel warning, config and snapshot preserved, no render temp (rc=$rc)"
fi
rm -f "$state_snap" "$WARNFILE"

# --- 5b. unsafe examine (FIFO): helper fails closed, nothing is touched -----
rm -f "$install_dir/www/config/config.js"
mkfifo "$install_dir/www/config/config.js"
WARNFILE="$TMP/5b-warnings.warnings"
rm -f "$WARNFILE"
export WARNFILE
rc=0
export -f owntracks_update_frontend_config owntracks_render_frontend_config \
    owntracks_safe_copy_to_etc ynh_config_add ynh_print_warn ynh_safe_rm
export YNH_APP_BASEDIR install_dir recorder_broker_dir app path domain user frontend_user
timeout 10 bash -c 'owntracks_update_frontend_config' 2>/dev/null || rc=$?
if [ "$rc" -ne 0 ] && [ -s "$WARNFILE" ] && [ -p "$install_dir/www/config/config.js" ]; then
    ok "unsafe examine (FIFO) warns, fails closed without touching anything, never hangs"
else
    ko "unsafe examine (FIFO) warns, fails closed without touching anything, never hangs (rc=$rc)"
fi
rm -f "$WARNFILE" "$install_dir/www/config/config.js"
unset WARNFILE
rm -f "$install_dir/www/config/config.js"

# --- 6. change_url: comparison against old_domain/old_path ------------------
# During change_url, $domain/$path already hold the NEW values while the
# deployed config was generated with the old ones; the comparison must use
# old_domain/old_path, otherwise a genuine generated config is flagged (and
# backed up) spuriously. The deployed file is built by direct substitution
# (simulating ynh templating), independently of the helpers under test.
domain="new.example.tld"
path="/owntracks-new"
sed -e 's@__PATH__/@/owntracks-old/@g' -e 's@__PATH__@/owntracks-old@g' \
    -e 's@__DOMAIN__@old.example.tld@g' -e 's@__FRONTEND_USER__@alice@g' \
    "$YNH_APP_BASEDIR/conf/config.example.js" > "$install_dir/www/config/config.js"
WARNINGS=()
owntracks_update_frontend_config "" "old.example.tld" "/owntracks-old"
if [ "${#WARNINGS[@]}" -eq 0 ] \
    && grep -qF 'baseUrl: "https://new.example.tld/owntracks-new/recorder/"' "$install_dir/www/config/config.js"; then
    ok "change_url compares against old_domain/old_path and regenerates with the new URL"
else
    ko "change_url compares against old_domain/old_path and regenerates with the new URL"
fi

# ... and a config generated with the NEW values must also not be flagged.
WARNINGS=()
owntracks_update_frontend_config
if [ "${#WARNINGS[@]}" -eq 0 ]; then
    ok "config matching the new URL rendering is not flagged"
else
    ko "config matching the new URL rendering is not flagged"
fi

# --- 7. private snapshots are consumed after success (no leftovers) --------
# A root-private state snapshot that matches a generated rendering is
# consumed by the helper: after a successful run no .config.js.* working
# files may remain in the root-controlled directory (only backups).
state_snap="$recorder_broker_dir/.config.js.state-test"
owntracks_render_frontend_config current > "$state_snap"
chmod 640 "$state_snap"
owntracks_update_frontend_config "$state_snap"
if [ -e "$state_snap" ]; then
    ko "provided root-private snapshot is consumed (removed) on success"
else
    ok "provided root-private snapshot is consumed (removed) on success"
fi
if [ "$(find "$recorder_broker_dir" -name '.config.js*' | wc -l)" -eq 0 ]; then
    ok "no working snapshot files remain in the root-controlled directory"
else
    ko "no working snapshot files remain in the root-controlled directory"
fi

echo
if [ "$fail" -eq 0 ]; then
    echo "All frontend config tests passed ($pass checks)."
    exit 0
else
    echo "$fail frontend config test(s) failed ($pass passed)."
    exit 1
fi
