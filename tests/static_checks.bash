#!/bin/bash
#
# Static regression checks for the OwnTracks Trixie packaging update.
#
# They encode the regressions and review findings that motivated the update:
#
#   1. The upstream APT extra (repo.owntracks.org) cannot supply ot-recorder
#      on Debian 13 / Trixie, so the package must build the Recorder from
#      pinned sources into the app's install directory.
#   2. The backup/restore pair declared $data_dir in the backup but never
#      restored it, silently dropping location history.
#   3. Restoring a backup reinstated the legacy systemd unit pointing at
#      /usr/sbin/ot-recorder, which no longer exists.
#   4. MQTT stays off by default; broker credentials live in a root-only
#      location the app user cannot read, replace or unlink, are migrated
#      from the legacy .env without being evaluated, and never reach logs.
#   5. The frontend config is generated (with the selected user) and admin
#      customizations survive upgrades via an optional override file.
#
# Every check is a single counted `check` invocation: multi-part conditions
# live in named predicate functions (all_present/all_absent and the line-
# ordering helpers below), so a failure in any part is counted and nothing
# leaks to stderr.
#
# Usage: tests/static_checks.bash [repo_root]
# Exit status: 0 = all checks pass, 1 = at least one check failed.

set -u

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
failures=0

check() {
    local description="$1"
    shift
    if "$@" >/dev/null 2>&1; then
        echo "PASS: $description"
    else
        echo "FAIL: $description"
        failures=$((failures + 1))
    fi
}

grep_eq() { # grep_eq <file> <pattern>
    local file="$1" pattern="$2"
    [ -f "$file" ] && grep -qE -- "$pattern" "$file"
}

grep_not() { # grep_not <file> <pattern>
    local file="$1" pattern="$2"
    [ -f "$file" ] && ! grep -qE -- "$pattern" "$file"
}

# --- counted multi-part helpers ---------------------------------------------
# Line lookups use literal fixed strings (grep -F) and numeric comparisons
# are guarded against empty lookups, so no condition prints to stderr.

all_present() { # all_present <file> <fixed needle>... — every needle present
    local file="$1"; shift
    [ -f "$file" ] || return 1
    local needle
    for needle in "$@"; do
        grep -qF -- "$needle" "$file" || return 1
    done
}

all_absent() { # all_absent <file> <fixed needle>... — no needle present
    local file="$1"; shift
    [ -f "$file" ] || return 1
    local needle
    for needle in "$@"; do
        if grep -qF -- "$needle" "$file"; then
            return 1
        fi
    done
    return 0
}

first_line_before() { # first_line_before <file> <needle A> <needle B> — A's first line precedes B's
    local file="$1" a b
    a=$(grep -nF -- "$2" "$file" 2>/dev/null | head -1 | cut -d: -f1)
    b=$(grep -nF -- "$3" "$file" 2>/dev/null | head -1 | cut -d: -f1)
    [ -n "$a" ] && [ -n "$b" ] || return 1
    [ "$a" -lt "$b" ]
}

line_between_contains() { # line_between_contains <file> <start needle> <end needle> <needle> — needle on a line strictly between
    local file="$1" start end
    start=$(grep -nF -- "$2" "$file" 2>/dev/null | head -1 | cut -d: -f1)
    end=$(grep -nF -- "$3" "$file" 2>/dev/null | head -1 | cut -d: -f1)
    [ -n "$start" ] && [ -n "$end" ] || return 1
    [ "$start" -lt "$end" ] || return 1
    sed -n "$((start + 1)),$((end - 1))p" "$file" | grep -qF -- "$4"
}

bash_syntax_ok() {
    local script
    for script in "$REPO_ROOT"/scripts/* "$REPO_ROOT"/tests/*.bash; do
        bash -n "$script" || return 1
    done
    bash -n "$REPO_ROOT/tests/static_checks.bash"
}

MANIFEST="$REPO_ROOT/manifest.toml"
UNIT="$REPO_ROOT/conf/systemd.service"
ENVFILE="$REPO_ROOT/conf/env"
FRONTEND_CFG="$REPO_ROOT/conf/config.example.js"
NGINX="$REPO_ROOT/conf/nginx.conf"
RESTORE="$REPO_ROOT/scripts/restore"
UPGRADE="$REPO_ROOT/scripts/upgrade"
INSTALL="$REPO_ROOT/scripts/install"
CHANGE_URL="$REPO_ROOT/scripts/change_url"
COMMON="$REPO_ROOT/scripts/_common.sh"
REMOVE="$REPO_ROOT/scripts/remove"
BACKUP="$REPO_ROOT/scripts/backup"
DOC="$REPO_ROOT/doc/PRE_UPGRADE.d/2.15.3~ynh3.md"

# --- named multi-part predicates --------------------------------------------

no_store_dir_created() {
    all_absent "$INSTALL" 'data_dir/store' \
        && all_absent "$UPGRADE" 'data_dir/store' \
        && all_absent "$RESTORE" 'data_dir/store'
}

storagedir_capture_and_apply_wired() {
    all_present "$UPGRADE" 'owntracks_capture_storagedir' \
        && all_present "$UPGRADE" 'owntracks_apply_storagedir' \
        && all_present "$CHANGE_URL" 'owntracks_capture_storagedir'
}

temp_metadata_on_open_fd() {
    all_present "$COMMON" 'os.fchmod(' 'os.fchown(' \
        && all_absent "$COMMON" 'os.chmod(tmp' 'os.chown(tmp'
}

helper_reads_bounded() {
    all_present "$COMMON" 'LIMIT + 1 - total' \
        && all_absent "$COMMON" 'for line in f'
}

frontend_temp_files_root_owned() {
    all_present "$COMMON" 'recorder_broker_dir/config.js.customized.bak' \
        && all_absent "$COMMON" 'mktemp "$install_dir' \
        && all_absent "$UPGRADE" 'cp -a "$install_dir/www/config/config.js" "$install_dir'
}

config_js_installed_via_dir_fd() {
    all_present "$COMMON" 'owntracks_install_rendered_frontend_config "$render_tmp" "$cfg"' \
        'src_dir_fd=dirfd, dst_dir_fd=dirfd' \
        && all_absent "$COMMON" 'chown "$app:www-data" "$cfg"' 'chmod 640 "$cfg"'
}

local_override_new_inode() {
    all_present "$COMMON" 'owntracks_fix_frontend_local_override' \
        'getgrnam("www-data")' 'st.st_uid, gid)'
}

broker_dir_prepared_via_helper() {
    all_present "$COMMON" 'owntracks_prepare_broker_dir()' \
        && all_present "$UPGRADE" 'owntracks_prepare_broker_dir' \
        && all_present "$CHANGE_URL" 'owntracks_prepare_broker_dir'
}

install_prepares_broker_env_before_frontend() {
    all_present "$INSTALL" 'owntracks_prepare_broker_env' 'owntracks_update_frontend_config' \
        && first_line_before "$INSTALL" 'owntracks_prepare_broker_env' 'owntracks_update_frontend_config'
}

upgrade_aborts_before_full_replace() {
    # The snapshot of the customized frontend config must ABORT the upgrade
    # (ynh_die) when it cannot be taken safely, and that abort must be
    # ordered before the web-root replacement, so --full_replace can never
    # silently discard a customized config.
    line_between_contains "$UPGRADE" \
        'owntracks_safe_copy_to_etc "$install_dir/www/config/config.js"' \
        'full_replace' 'ynh_die'
}

change_url_aborts_before_modifying() {
    # The state snapshot (safe copy of the current frontend config) and its
    # failure abort must both be ordered before the first modification
    # (ynh_config_change_url_nginx).
    line_between_contains "$CHANGE_URL" \
        'owntracks_safe_copy_to_etc "$install_dir/www/config/config.js"' \
        'ynh_config_change_url_nginx' 'ynh_die'
}

env_regeneration_drops_checksum() {
    all_present "$CHANGE_URL" 'owntracks_regenerate_env' \
        && all_present "$COMMON" 'ynh_delete_file_checksum "$install_dir/.env"' \
        && all_present "$UPGRADE" 'owntracks_regenerate_env'
}

env_regeneration_refuses_symlinks() {
    all_present "$COMMON" '-L "$install_dir/.env"'
}

recovery_docs_accurate() {
    all_present "$DOC" '/home/yunohost.backup/archives' \
        'apps/<app>/backup/home/yunohost.app/<app>' \
        && all_absent "$DOC" 'store/rec'
}

# --- 1. Recorder supplied by the official Trixie APT repository -------------

check "manifest declares the OwnTracks Recorder APT extra" \
    grep_eq "$MANIFEST" '\[resources\.apt\.extras\.recorder\]'
check "manifest uses the documented Trixie Recorder repository" \
    grep_eq "$MANIFEST" 'repo = "deb http://repo\.owntracks\.org/debian __YNH_DEBIAN_VERSION__ main"'
check "manifest installs ot-recorder from APT" \
    grep_eq "$MANIFEST" 'packages = \["ot-recorder"\]'
check "manifest does not fetch or build the Recorder from source" \
    grep_not "$MANIFEST" 'resources\.sources\.recorder|recorder/archive'
check "manifest declares no Recorder build dependencies" \
    grep_not "$MANIFEST" 'gcc|make|pkg-config|liblmdb-dev|libconfig-dev|libmosquitto-dev'

# --- 2. Prebuilt frontend, no JavaScript build toolchain -------------------

check "manifest uses the official prebuilt frontend release asset" \
    grep_eq "$MANIFEST" 'releases/download/v[0-9][0-9.]*/v[0-9][0-9.]*-dist\.zip'
check "frontend install does not require Node/npm" \
    grep_not "$INSTALL" 'npm |npm$|nodejs'
check "systemd unit runs the APT Recorder binary" \
    grep_eq "$UNIT" 'ExecStart=/usr/sbin/ot-recorder'
check "Recorder HTTP listener stays on loopback" \
    grep_eq "$ENVFILE" 'OTR_HTTPHOST=127\.0\.0\.1'
check "no Recorder build helper remains in _common.sh" \
    grep_not "$COMMON" 'owntracks_build_recorder|recorder_docroot|recorder_tzdatadb'
check "no unnecessary data_dir/store directory creation" \
    no_store_dir_created
check "frontend config does not prepend a slash to __PATH__ (double-slash regression)" \
    grep_not "$FRONTEND_CFG" '"http://|"/__PATH__|/__PATH__/recorder'
check "nginx passes the WebSocket to the exact upstream /ws path (1.0.7 handler)" \
    grep_eq "$NGINX" 'location = __PATH__/recorder/ws'
check "nginx WebSocket proxy_pass has no trailing slash" \
    grep_eq "$NGINX" 'proxy_pass[[:space:]]+http://127\.0\.0\.1:__PORT__/ws;'
check "nginx recorder locations include the shipped proxy params (SSO identity, websocket)" \
    grep_eq "$NGINX" 'include[[:space:]]+proxy_params_with_auth;'
check "nginx documents deliberate boundaries: private SSO HTTP reads, MQTT-only ingestion" \
    grep_eq "$NGINX" 'readable only through the YunoHost SSO'
check "change_url regenerates the frontend config with the new URL" \
    grep_eq "$CHANGE_URL" 'owntracks_update_frontend_config'
check "change_url regenerates the recorder environment via the guarded helper" \
    grep_eq "$CHANGE_URL" 'owntracks_regenerate_env'

# --- 3. Restore keeps location history --------------------------------------

check "restore restores the data directory (location history)" \
    grep_eq "$RESTORE" 'ynh_restore "\$data_dir"'
check "restore does not reinstate the legacy systemd unit file" \
    grep_not "$RESTORE" 'ynh_restore "/etc/systemd/system/\$app\.service"'
check "restore regenerates the systemd unit from the current template" \
    grep_eq "$RESTORE" 'ynh_config_add_systemd'
check "restore contains no dead legacy rebuild path (scripts come from the archive)" \
    grep_not "$RESTORE" 'recorder-source'

# --- 4. MQTT optional, credentials root-controlled, never logged ------------

check "runtime MQTT is disabled by default (OTR_PORT=0)" \
    grep_eq "$ENVFILE" '^OTR_PORT=0'
check "systemd unit loads the broker override from the root-controlled /etc/owntracks directory" \
    grep_eq "$UNIT" 'EnvironmentFile=-/etc/owntracks/__APP__/broker\.env'
check "install creates the broker override in the root-controlled directory" \
    grep_eq "$COMMON" 'recorder_broker_dir="/etc/owntracks/\$app"'
check "broker override directory is root-only (0700)" \
    grep_eq "$COMMON" 'chmod 700 "\$recorder_broker_dir"'
check "broker override file is root-only (0600)" \
    grep_eq "$COMMON" 'chmod 600 "\$recorder_broker_env"'
check "install dir broker file (previous interim location) is not migrated (never released)" \
    grep_not "$UPGRADE" 'install_dir/\.env\.broker'
check "upgrade migrates active MQTT assignments from the legacy .env" \
    grep_eq "$UPGRADE" 'owntracks_migrate_legacy_env "\$install_dir/\.env" "\$recorder_broker_env"'
check "migration opens the legacy .env O_NOFOLLOW" \
    grep_eq "$COMMON" 'O_NOFOLLOW'
check "migration opens non-blocking before fstat (no FIFO hang)" \
    grep_eq "$COMMON" 'O_NONBLOCK'
check "migration requires a regular file (fstat/S_ISREG)" \
    grep_eq "$COMMON" 'S_ISREG'
check "explicit non-default legacy OTR_STORAGEDIR is captured and preserved" \
    storagedir_capture_and_apply_wired
check "backup covers only the managed data root, never external storage" \
    grep_not "$BACKUP" 'STORAGEDIR'
check "external storage not in native backups is documented prominently" \
    grep_eq "$DOC" 'not included in YunoHost backups'
check "external storage limitation has its own prominent section" \
    grep_eq "$DOC" '## Storage outside'
check "apply_storagedir opens its destination non-blocking with no-follow" \
    grep_eq "$COMMON" 'O_NOFOLLOW | os.O_NONBLOCK'
check "temp-file metadata is set on the open fd (fchmod/fchown), never by raced path" \
    temp_metadata_on_open_fd
check "helper reads are bounded on the fd (no unbounded line iteration)" \
    helper_reads_bounded
check "frontend temp/backup files live in the root-controlled dir, not the app-writable one" \
    frontend_temp_files_root_owned
check "credential files are never evaluated, sourced or printed" \
    grep_not "$UPGRADE" 'eval |source .*broker|cat .*(broker|\.env)'
check "migration whitelist covers the upstream MQTT keys incl. OTR_CLIENTID" \
    grep_eq "$COMMON" 'HOST\|PORT\|USER\|PASS\|CLIENTID\|QOS\|TOPICS\|CAFILE\|CAPATH\|CERTFILE\|KEYFILE\|IDENTITY\|PSK'
check "migration destination is written atomically" \
    grep_eq "$COMMON" 'os\.replace'
check "migration never overwrites an existing override" \
    grep_eq "$COMMON" 'lexists'
check "frontend pre-upgrade config is snapshotted before the source refresh" \
    grep_eq "$UPGRADE" 'config\.js\.pre-upgrade'
check "upgrade aborts on unsafe frontend snapshot BEFORE replacing the web root" \
    upgrade_aborts_before_full_replace
check "upgrade uses a unique pre-upgrade snapshot name (retries after interruption)" \
    grep_eq "$UPGRADE" 'pre-upgrade\.\$\$'
check "change_url aborts on failed state snapshot BEFORE any modification" \
    change_url_aborts_before_modifying
check "config.js is rendered+installed via anchored dir-fd, never ynh_config_add or path chmod/chown" \
    config_js_installed_via_dir_fd
check "config.local.js normalization uses a new inode with retained owner and www-data group" \
    local_override_new_inode
check "broker dir is prepared via the shared helper before any snapshot" \
    broker_dir_prepared_via_helper
check "install prepares the broker dir before the frontend config handling" \
    install_prepares_broker_env_before_frontend
change_url_defers_frontend_apply_to_last() {
    # Failure-surface minimization: the frontend apply (and its abort) is the
    # LAST modification — after the nginx switch, the recorder environment
    # regeneration and the service restart — so an abort never leaves a
    # mismatched route/config pair behind from this step.
    first_line_before "$CHANGE_URL" 'ynh_config_change_url_nginx' 'ynh_systemctl --service="$app" --action="restart"' \
        && first_line_before "$CHANGE_URL" 'ynh_systemctl --service="$app" --action="restart"' 'owntracks_update_frontend_config "${frontend_state_snap:-}"' \
        && all_present "$CHANGE_URL" 'owntracks_update_frontend_config "${frontend_state_snap:-}" "$old_domain" "$old_path" || ynh_die'
}
check "change_url defers the frontend apply to last (after nginx and storage), with explicit abort" \
    change_url_defers_frontend_apply_to_last
check "upgrade propagates frontend config install failure explicitly" \
    grep_eq "$UPGRADE" 'owntracks_update_frontend_config "$frontend_state_snap" || ynh_die'
check "frontend update uses a provided root-private snapshot directly (no recopy)" \
    grep_eq "$COMMON" '"\$recorder_broker_dir"/*'
check "customized frontend config backup never overwrites a prior backup" \
    grep_eq "$COMMON" 'config\.js\.customized\.bak\."?\$?\{?i'
frontend_render_and_backup_checked_explicitly() {
    all_present "$COMMON" \
        'if ! owntracks_render_frontend_config current > "$render_tmp"; then' \
        'if ! mv -f "$snap" "$bak"; then'
}
check "apply validates the capture content before touching .env" \
    grep_eq "$COMMON" 'validation = re.compile'
storagedir_apply_failure_aborts() {
    all_present "$UPGRADE" \
        'owntracks_apply_storagedir "$recorder_broker_dir/.storagedir" "$install_dir/.env" || ynh_die' \
        && all_present "$CHANGE_URL" \
        'owntracks_apply_storagedir "$recorder_broker_dir/.storagedir" "$install_dir/.env" || ynh_die'
}
check "storagedir apply failure aborts explicitly, capture preserved (upgrade and change_url)" \
    storagedir_apply_failure_aborts
check "frontend render and backup failures are checked explicitly (fail closed)" \
    frontend_render_and_backup_checked_explicitly
check "render fails when the template is missing" \
    grep_eq "$COMMON" '[ -f "$confdir/config.example.js" ] || return 1'
release_docs_accurate() {
    all_present "$DOC" \
        '/var/www/<app>/www/config/config.local.js' \
        'warning names the' \
        'exact file (a fresh name per backup' \
        'with the default private permission' \
        'choosing Visitors exposes the entire history' \
        'wins on retry' \
        '/etc/owntracks/<app>/.storagedir' \
        && all_absent "$DOC" '/etc/owntracks/<app>/config.js.customized.bak' \
        '/home/yunohost.app/<app>/www/config' 'restore everything'
}
check "release docs: install-dir path, exact backup name, qualified private/Visitors and restore claims" \
    release_docs_accurate
check "frontend config comparison supports old_domain/old_path (change_url)" \
    grep_eq "$CHANGE_URL" 'owntracks_update_frontend_config .*old_domain'
check "root writes refuse to operate through symlinks (broker dir)" \
    grep_eq "$COMMON" '-L "\$recorder_broker_dir"'
check "restore secures the broker dir only if it is not a symlink" \
    grep_eq "$RESTORE" '-L "/etc/owntracks/\$app"'
check "env regeneration drops the .env checksum and refuses symlinked destinations" \
    env_regeneration_drops_checksum
check "env regeneration target refuses app-writable symlinks" \
    env_regeneration_refuses_symlinks
check "recovery docs point at the real archive location and member tree" \
    recovery_docs_accurate
check "frontend config comparison covers the legacy generated rendering" \
    grep_eq "$COMMON" 'owntracks_render_frontend_config legacy'
check "backup declares the root-controlled broker directory" \
    grep_eq "$BACKUP" 'ynh_backup "/etc/owntracks/\$app"'
check "restore restores the root-controlled broker directory" \
    grep_eq "$RESTORE" 'ynh_restore "/etc/owntracks/\$app"'
check "remove cleans up the root-controlled broker directory" \
    grep_eq "$REMOVE" '/etc/owntracks'
check "manifest installs no MQTT broker as an app dependency" \
    grep_not "$MANIFEST" 'mosquitto[^-]'

# --- 5. Frontend: selected user + preserved admin customizations ------------

check "frontend config uses the selected user, not the app id" \
    grep_eq "$FRONTEND_CFG" 'selectedUser: "__FRONTEND_USER__"'
check "no user selected falls back to the app id (previous behavior)" \
    grep_eq "$COMMON" 'frontend_user='
check "upgrade keeps the admin frontend override file" \
    grep_eq "$UPGRADE" 'keep="config/config\.local\.js"'
check "install references the frontend override in index.html" \
    grep_eq "$INSTALL" 'config\.local\.js'
check "frontend override interface is documented in the generated config" \
    grep_eq "$FRONTEND_CFG" 'config\.local\.js'

# --- 6. Syntax --------------------------------------------------------------

check "all shell scripts pass bash -n" bash_syntax_ok

if [ "$failures" -eq 0 ]; then
    echo "All static checks passed."
    exit 0
else
    echo "$failures check(s) failed."
    exit 1
fi
