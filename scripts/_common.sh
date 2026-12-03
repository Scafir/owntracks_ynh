#!/bin/bash

#=================================================
# COMMON VARIABLES AND CUSTOM HELPERS
#=================================================

# Root-controlled directory for the optional MQTT broker credentials. It
# deliberately lives outside the app-writable install directory: the app
# user can neither read nor replace/unlink the file there. The directory is
# root:root 0700 and the file root:root 0600; systemd reads the file (as
# root, before dropping privileges) via EnvironmentFile= in the unit.
recorder_broker_dir="/etc/owntracks/$app"
recorder_broker_env="$recorder_broker_dir/broker.env"

# Default account preselected in the frontend: the user chosen at install,
# falling back to the app id (previous behavior) when none was chosen.
frontend_user="${user:-$app}"

# OTR_ variables of the MQTT connection, per the upstream Recorder defaults
# (misc.c get_defaults() and etc/ot-recorder.default). Only these are ever
# migrated from a legacy .env; nothing else, and never evaluated.
recorder_mqtt_keys='HOST|PORT|USER|PASS|CLIENTID|QOS|TOPICS|CAFILE|CAPATH|CERTFILE|KEYFILE|IDENTITY|PSK'

# Bounded, secret-safe migration of active MQTT assignments from a legacy
# .env (upstream 2.15.3~ynh2 layout) to the root-controlled broker override.
#
# The source is opened with O_NOFOLLOW|O_NONBLOCK and must be a regular
# file — checked via fstat on the already-open descriptor, so a symlink is
# never followed and no special file (e.g. a FIFO, which would block on
# open or read) is ever read; the size is capped. Matching lines are copied
# verbatim (indentation, spacing around "=" and quoting preserved, which
# systemd EnvironmentFile parsing accepts) into a private 0600 temporary
# file that atomically replaces the destination. An existing destination is
# never overwritten: an intentionally configured override always wins.
# Values are never evaluated, sourced or printed; exit status is non-zero
# when something is wrong (3: missing/symlink, 4: not a regular file,
# 5: too large, 1: destination exists, 2: bad usage) and zero on success,
# including "nothing to migrate".
owntracks_migrate_legacy_env() {
    local src="$1" dst="$2"
    [ -n "${src:-}" ] && [ -n "${dst:-}" ] || return 2
    [ -e "$dst" ] && return 1
    python3 - "$src" "$dst" "$recorder_mqtt_keys" <<'PY'
import os, re, stat, sys, tempfile

LIMIT = 65536
src, dst, keys = sys.argv[1], sys.argv[2], sys.argv[3]
pattern = re.compile(r"^[ \t]*OTR_(?:%s)[ \t]*=.*\n?" % keys, re.MULTILINE)

try:
    fd = os.open(src, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
except OSError:
    sys.exit(3)  # missing, or a symlink: never follow it
try:
    st = os.fstat(fd)
    if not stat.S_ISREG(st.st_mode):
        sys.exit(4)  # special file (FIFO, device, ...): never read it
    # Bounded even under concurrent growth: at most LIMIT+1 bytes are read.
    parts, total = [], 0
    while total <= LIMIT:
        chunk = os.read(fd, LIMIT + 1 - total)
        if not chunk:
            break
        parts.append(chunk)
        total += len(chunk)
    if total > LIMIT:
        sys.exit(5)  # oversized: not a plausible .env
except OSError:
    sys.exit(3)
text = b"".join(parts).decode("utf-8", errors="surrogateescape")
migrated = [m.group(0) for m in pattern.finditer(text)]
if not migrated:
    sys.exit(0)  # no active MQTT settings: nothing to do, not an error

dirn = os.path.dirname(dst) or "."
tmp = None
try:
    fd2, tmp = tempfile.mkstemp(dir=dirn, prefix=".broker.env.")
    with os.fdopen(fd2, "wb") as w:
        w.write("".join(migrated).encode("utf-8", errors="surrogateescape"))
        w.flush()
        os.fsync(w.fileno())
        os.fchmod(w.fileno(), 0o600)  # on the open fd, not by path
    if os.path.lexists(dst):
        sys.exit(1)  # never overwrite an intentionally existing override
    os.replace(tmp, dst)
    tmp = None
finally:
    if tmp is not None:
        try:
            os.unlink(tmp)
        except OSError:
            pass
PY
}

# Bounded reader shared by the storage-directory helpers: reads the last
# OTR_STORAGEDIR assignment from src (same O_NOFOLLOW|O_NONBLOCK,
# regular-file-only, size-capped discipline as the MQTT migration) and, if
# the LAST assignment's value is non-empty and differs from the default,
# writes that original line to the capture file (atomically, 0600).
# Otherwise the capture file is left empty. systemd semantics: the last
# assignment in the file wins, so a default or empty assignment after a
# custom one means there is no custom setting. Comparison strips surrounding
# quotes (unquoted and fully-quoted paths are recognized; anything else is
# treated as a distinct path and preserved verbatim). The value is never
# printed. Exit 0 when done; the capture file is empty when there is no
# custom setting.
owntracks_capture_storagedir() {
    local src="$1" capture="$2" default="${3:-$data_dir}"
    [ -n "${src:-}" ] && [ -n "${capture:-}" ] || return 2
    python3 - "$src" "$capture" "${default%/}" <<'PY'
import os, re, stat, sys, tempfile

src, capture, default = sys.argv[1], sys.argv[2], sys.argv[3]
LIMIT = 65536
pattern = re.compile(r"^[ \t]*OTR_STORAGEDIR[ \t]*=[ \t]*(.*?)[ \t]*(\n|$)", re.MULTILINE)

try:
    fd = os.open(src, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
except OSError:
    sys.exit(3)
try:
    st = os.fstat(fd)
    if not stat.S_ISREG(st.st_mode):
        sys.exit(4)
    # Bounded even under concurrent growth: at most LIMIT+1 bytes are read.
    parts, total = [], 0
    while total <= LIMIT:
        chunk = os.read(fd, LIMIT + 1 - total)
        if not chunk:
            break
        parts.append(chunk)
        total += len(chunk)
    if total > LIMIT:
        sys.exit(5)
except OSError:
    sys.exit(3)
text = b"".join(parts).decode("utf-8", errors="surrogateescape")
last_value, last_line = None, None
for m in pattern.finditer(text):
    last_value = m.group(1).strip().strip('"').strip("'")
    last_line = m.group(0).rstrip("\n")

custom = last_line if (last_value and last_value.rstrip("/") != default) else None

if custom is None and os.path.lexists(capture):
    # Retry-safe: a pending capture from a failed earlier run is kept —
    # the destination .env may already have been regenerated to the default
    # by that run, so an empty fresh capture must not discard it. The apply
    # step validates the content before touching anything.
    sys.exit(0)
if custom is None:
    sys.exit(0)  # nothing to record and nothing pending

dirn = os.path.dirname(capture) or "."
tmp = None
try:
    fd2, tmp = tempfile.mkstemp(dir=dirn, prefix=".storagedir.")
    with os.fdopen(fd2, "wb") as w:
        if custom is not None:
            w.write((custom + "\n").encode("utf-8", errors="surrogateescape"))
        w.flush()
        os.fsync(w.fileno())
        os.fchmod(w.fileno(), 0o600)  # on the open fd, not by path
    os.replace(tmp, capture)
    tmp = None
finally:
    if tmp is not None:
        try:
            os.unlink(tmp)
        except OSError:
            pass
sys.exit(0)  # capture file is empty when no custom setting was found
PY
}

# Apply a captured OTR_STORAGEDIR line to a (freshly regenerated) .env: the
# default assignment emitted by the template is replaced by the historical
# one so an existing history tree keeps being used — history is never moved
# or shadowed. The destination is read through the same safe discipline as
# the other helpers (a single O_NOFOLLOW|O_NONBLOCK open with fstat on that
# fd: no symlink is followed and no special file such as a FIFO is ever
# read; bounded size), with mode and ownership taken from the same fd stat.
# The rewrite is atomic. Exit 3 = missing/symlink, 4 = not a regular file,
# 5 = too large. The value is never printed.
owntracks_apply_storagedir() {
    local capture="$1" dst="$2"
    [ -n "${capture:-}" ] && [ -n "${dst:-}" ] || return 2
    [ -s "$capture" ] || return 0
    python3 - "$capture" "$dst" <<'PY'
import os, re, stat, sys, tempfile

capture, dst = sys.argv[1], sys.argv[2]
capture, dst = sys.argv[1], sys.argv[2]
pattern = re.compile(r"^[ \t]*OTR_STORAGEDIR[ \t]*=.*", re.MULTILINE)
LIMIT = 65536
with open(capture, "rb") as f:
    custom = f.read(LIMIT + 1).decode("utf-8", errors="surrogateescape").strip()
if len(custom) > LIMIT:
    sys.exit(5)
if not custom:
    sys.exit(0)
# A capture must be exactly one OTR_STORAGEDIR assignment (produced by the
# capture step); anything else is rejected without touching the destination.
validation = re.compile(r"^[ \t]*OTR_STORAGEDIR[ \t]*=[^\n]*$")
if "\n" in custom or not validation.match(custom):
    sys.exit(5)

try:
    fd = os.open(dst, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
except OSError:
    sys.exit(3)  # missing, or a symlink: never follow it
try:
    st = os.fstat(fd)
    if not stat.S_ISREG(st.st_mode):
        sys.exit(4)  # special file (FIFO, device, ...): never read it
    # Bounded even under concurrent growth: at most LIMIT+1 bytes are read.
    parts, total = [], 0
    while total <= LIMIT:
        chunk = os.read(fd, LIMIT + 1 - total)
        if not chunk:
            break
        parts.append(chunk)
        total += len(chunk)
    if total > LIMIT:
        sys.exit(5)
except OSError:
    sys.exit(3)
text = b"".join(parts).decode("utf-8", errors="surrogateescape")

state = {"replaced": False}
def _repl(m):
    if state["replaced"]:
        return ""  # drop further duplicate assignments
    state["replaced"] = True
    # The match covers the full assignment line (without its newline);
    # keep the original line ending character for granted (\r vs LF).
    return custom + ("\r" if m.group(0).endswith("\r") else "")

out_text = pattern.sub(_repl, text)
if not state["replaced"]:
    if out_text and not out_text.endswith("\n"):
        out_text += "\n"
    out_text += custom + "\n"

dirn = os.path.dirname(dst) or "."
tmp = None
try:
    fd2, tmp = tempfile.mkstemp(dir=dirn, prefix=".env.")
    with os.fdopen(fd2, "wb") as w:
        w.write(out_text.encode("utf-8", errors="surrogateescape"))
        w.flush()
        os.fsync(w.fileno())
        # Metadata on the open fd, never by path afterwards: the parent
        # directory is app-writable, so a path-based chmod/chown could be
        # raced into touching a substituted file.
        os.fchmod(w.fileno(), stat.S_IMODE(st.st_mode))
        os.fchown(w.fileno(), st.st_uid, st.st_gid)  # keep original ownership
    os.replace(tmp, dst)  # rename: replaces even a raced-in symlink
    tmp = None
finally:
    if tmp is not None:
        try:
            os.unlink(tmp)
        except OSError:
            pass
PY
}

# Reference the optional admin frontend override file from index.html,
# idempotently. The override file (www/config/config.local.js) is kept by
# upgrades (--keep) and is never regenerated by the app.
owntracks_patch_frontend_index() {
    if ! grep -q 'config/config\.local\.js' "$install_dir/www/index.html"; then
        sed -i 's#<script src="./config/config.js"></script>#&\n    <script src="./config/config.local.js"></script>#' "$install_dir/www/index.html"
    fi
}

# Create and anchor the root-controlled broker directory (0700, root:root,
# never through a symlink).
owntracks_prepare_broker_dir() {
    mkdir -p "$recorder_broker_dir"
    if [ -L "$recorder_broker_dir" ] || [ ! -d "$recorder_broker_dir" ]; then
        ynh_die "$recorder_broker_dir is not a regular directory; refusing to write broker credentials."
    fi
    chmod 700 "$recorder_broker_dir"
    chown root:root "$recorder_broker_dir"
}

# Create or refresh the root-controlled broker override directory/file.
# Only writes the template when the file does not exist yet, so admin
# credentials are never overwritten. Refuses to operate if the directory
# path is a symlink (a root write must never land through an app-writable
# link).
owntracks_prepare_broker_env() {
    owntracks_prepare_broker_dir
    if [ ! -f "$recorder_broker_env" ]; then
        if [ -L "$recorder_broker_env" ]; then
            ynh_safe_rm "$recorder_broker_env"
        fi
        ynh_config_add --template="env.broker" --destination="$recorder_broker_env"
    fi
    chown root:root "$recorder_broker_env"
    chmod 600 "$recorder_broker_env"
}

# Regenerate the app .env: drop the stored checksum first (so no diff of a
# possibly credential-bearing legacy file is emitted into the log) and never
# write through an app-writable symlink at the destination.
owntracks_regenerate_env() {
    if [ -L "$install_dir/.env" ]; then
        ynh_safe_rm "$install_dir/.env"
    fi
    ynh_delete_file_checksum "$install_dir/.env"
    ynh_config_add --template="env" --destination="$install_dir/.env"
}

# Secure the install directory layout.
owntracks_secure_install_dir() {
    chmod -R o-rwx "$install_dir"
    chown -R "$app:www-data" "$install_dir"
}

# Render the frontend config the way ynh_config_add does — for the current
# template, or for the legacy 2.15.3~ynh2 template — so that an existing
# config.js can be told apart from anything the package itself generates
# (i.e. recognized as an admin customization). Optional $2/$3 override the
# domain/path used for rendering (change_url compares against
# old_domain/old_path while $domain/$path already hold the new values).
owntracks_render_frontend_config() {
    local mode="$1" rdomain="${2:-${domain:-}}" rpath="${3:-${path:-}}" line confdir
    confdir="${YNH_APP_BASEDIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}/conf"
    if [ "$mode" = "legacy" ]; then
        while IFS= read -r line; do
            # Reproduce ynh templating: "__PATH__/" collapses to "/" for a
            # root install (no "//").
            if [ "$rpath" = "/" ]; then line="${line//__PATH__\//\/}"; fi
            line="${line//__PATH__/$rpath}"
            line="${line//__DOMAIN__/$rdomain}"
            line="${line//__APP__/${app:-}}"
            printf '%s\n' "$line"
        done <<'EOF'
// Here you can overwite the default configuration values
window.owntracks = window.owntracks || {};
window.owntracks.config = {
    api: {
        baseUrl: "https://__DOMAIN__/__PATH__/recorder/",
    },
    router: {
        basePath: "/__PATH__",
    },
    selectedUser: "__APP__",
};
EOF
    else
        # Fail (rather than render an empty config) when the template is
        # unavailable.
        [ -f "$confdir/config.example.js" ] || return 1
        while IFS= read -r line; do
            if [ "$rpath" = "/" ]; then line="${line//__PATH__\//\/}"; fi
            line="${line//__PATH__/$rpath}"
            line="${line//__DOMAIN__/$rdomain}"
            line="${line//__FRONTEND_USER__/${frontend_user:-}}"
            printf '%s\n' "$line"
        done < "$confdir/config.example.js"
    fi
}

# Regenerate www/config/config.js from the current template. A pre-existing
# file that matches neither the current nor the legacy generated rendering is
# an admin customization: it is backed up (0600, outside the web root so it
# is never web-readable) under a fresh, never-overwritten name with a
# warning, because the new URL and selected user must win and arbitrary JS
# cannot be re-merged reliably — the supported customization path is the
# preserved www/config/config.local.js override. Optional $1: path to the
# config to examine (the pre-upgrade snapshot; defaults to the current
# config.js). Optional $2/$3: domain/path to compare against (change_url
# passes old_domain/old_path).
# Copy a frontend config file into the root-controlled broker directory
# using the bounded, symlink- and FIFO-safe read discipline shared by the
# other helpers: at most LIMIT+1 bytes are read from the opened descriptor
# (oversized sources are rejected), and the destination is written
# atomically (fd-created temp, fchmod 0600, rename) inside the root-only
# directory — no temporary or backup file is ever created inside the
# app-writable install directory. Exit non-zero when the source cannot be
# copied safely.
owntracks_safe_copy_to_etc() {
    local src="$1" dst="$2"
    [ -n "${src:-}" ] && [ -n "${dst:-}" ] || return 2
    python3 - "$src" "$dst" <<'PY'
import os, re, stat, sys, tempfile

LIMIT = 65536
src, dst = sys.argv[1], sys.argv[2]

try:
    fd = os.open(src, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
except OSError:
    sys.exit(3)  # missing, or a symlink: never follow it
try:
    st = os.fstat(fd)
    if not stat.S_ISREG(st.st_mode):
        sys.exit(4)  # special file (FIFO, device, ...): never read it
    # Bounded even under concurrent growth: at most LIMIT+1 bytes are read.
    parts, total = [], 0
    while total <= LIMIT:
        chunk = os.read(fd, LIMIT + 1 - total)
        if not chunk:
            break
        parts.append(chunk)
        total += len(chunk)
    if total > LIMIT:
        sys.exit(5)
except OSError:
    sys.exit(3)
data = b"".join(parts)

dirn = os.path.dirname(dst) or "."
tmp = None
try:
    fd2, tmp = tempfile.mkstemp(dir=dirn, prefix=".config.js.")
    with os.fdopen(fd2, "wb") as w:
        w.write(data)
        w.flush()
        os.fsync(w.fileno())
        os.fchmod(w.fileno(), 0o600)  # on the open fd, not by path
    if os.path.lexists(dst):
        sys.exit(1)  # never overwrite an existing backup
    os.replace(tmp, dst)
    tmp = None
finally:
    if tmp is not None:
        try:
            os.unlink(tmp)
        except OSError:
            pass
PY
}

# Install a rendered frontend config (from a root-private file) into the
# web root without ever touching app-writable paths by name: the parent
# directory chain is opened component-by-component with O_NOFOLLOW (a
# symlinked directory aborts), the new content is written to an exclusive
# no-follow temporary inode inside that anchored directory, metadata is set
# on the open fd (mode 0640, owner = app user, group = www-data), and the
# file atomically replaces the destination via rename (which never follows
# a symlink or special file at the destination). Exit 3 = unsafe path,
# 5 = rendered content too large, 6 = unknown app user/group.
owntracks_install_rendered_frontend_config() {
    local rendered="$1" dst="$2"
    [ -n "${rendered:-}" ] && [ -n "${dst:-}" ] || return 2
    python3 - "$rendered" "$dst" "$app" <<'PY'
import os, pwd, grp, stat, sys

LIMIT = 65536
rendered, dst, app_user = sys.argv[1], sys.argv[2], sys.argv[3]

with open(rendered, "rb") as f:
    data = f.read(LIMIT + 1)
if len(data) > LIMIT:
    sys.exit(5)
try:
    uid = pwd.getpwnam(app_user).pw_uid
except KeyError:
    uid = os.geteuid()
try:
    gid = grp.getgrnam("www-data").gr_gid
except KeyError:
    gid = os.getegid()

dirn, base = os.path.split(dst)
if not base:
    sys.exit(2)
try:
    dirfd = os.open("/", os.O_RDONLY | os.O_DIRECTORY)
    for part in [p for p in dirn.split("/") if p]:
        dirfd = os.open(part, os.O_RDONLY | os.O_NOFOLLOW | os.O_DIRECTORY, dir_fd=dirfd)
except OSError:
    sys.exit(3)  # missing dir or a symlinked component: never follow it

tmpname = None
try:
    tmpname = "." + base + ".tmp." + os.urandom(6).hex()
    tmpfd = os.open(tmpname, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                    0o600, dir_fd=dirfd)
    with os.fdopen(tmpfd, "wb") as w:
        w.write(data)
        w.flush()
        os.fsync(w.fileno())
        os.fchmod(w.fileno(), 0o640)
        os.fchown(w.fileno(), uid, gid)
    os.replace(tmpname, base, src_dir_fd=dirfd, dst_dir_fd=dirfd)
    tmpname = None
except OSError:
    sys.exit(3)
finally:
    if tmpname is not None:
        try:
            os.unlink(tmpname, dir_fd=dirfd)
        except OSError:
            pass
    os.close(dirfd)
PY
}

# Normalize an existing admin config.local.js (when present) into a fresh
# inode that nginx can read: the current file is read through the bounded,
# no-follow, regular-file-only discipline; the new inode keeps the original
# owner (uid taken from the fstat, so a hardlinked file's metadata is never
# changed in place), gets group www-data and mode 0640, and atomically
# replaces the destination via dir-fd rename. Missing file: no-op (exit 0).
owntracks_fix_frontend_local_override() {
    local local_cfg="$install_dir/www/config/config.local.js"
    [ -e "$local_cfg" ] || return 0
    python3 - "$local_cfg" "$app" <<'PY'
import os, pwd, grp, stat, sys

LIMIT = 65536
src, app_user = sys.argv[1], sys.argv[2]

try:
    fd = os.open(src, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
except OSError:
    sys.exit(3)  # missing, or a symlink: leave it alone
try:
    st = os.fstat(fd)
    if not stat.S_ISREG(st.st_mode):
        sys.exit(4)  # special file (FIFO, device, ...): leave it alone
    parts, total = [], 0
    while total <= LIMIT:
        chunk = os.read(fd, LIMIT + 1 - total)
        if not chunk:
            break
        parts.append(chunk)
        total += len(chunk)
    if total > LIMIT:
        sys.exit(5)  # oversized: leave it alone
except OSError:
    sys.exit(3)
data = b"".join(parts)

try:
    gid = grp.getgrnam("www-data").gr_gid
except KeyError:
    gid = os.getegid()

dirn, base = os.path.split(src)
try:
    dirfd = os.open("/", os.O_RDONLY | os.O_DIRECTORY)
    for part in [p for p in dirn.split("/") if p]:
        dirfd = os.open(part, os.O_RDONLY | os.O_NOFOLLOW | os.O_DIRECTORY, dir_fd=dirfd)
except OSError:
    sys.exit(3)

tmpname = None
try:
    tmpname = "." + base + ".tmp." + os.urandom(6).hex()
    tmpfd = os.open(tmpname, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                    0o600, dir_fd=dirfd)
    with os.fdopen(tmpfd, "wb") as w:
        w.write(data)
        w.flush()
        os.fsync(w.fileno())
        os.fchmod(w.fileno(), 0o640)
        os.fchown(w.fileno(), st.st_uid, gid)  # owner retained, group www-data
    os.replace(tmpname, base, src_dir_fd=dirfd, dst_dir_fd=dirfd)
    tmpname = None
except OSError:
    sys.exit(3)
finally:
    if tmpname is not None:
        try:
            os.unlink(tmpname, dir_fd=dirfd)
        except OSError:
            pass
    os.close(dirfd)
PY
}

owntracks_update_frontend_config() {
    local examine="${1:-$install_dir/www/config/config.js}"
    local cfg="$install_dir/www/config/config.js"
    local rdomain="${2:-${domain:-}}" rpath="${3:-${path:-}}"
    # Render FIRST, before anything else is touched: a failed render aborts
    # with the deployed configuration exactly as it was. Render always uses
    # the live domain/path/user; only the customization comparison below
    # uses the caller-provided (old) values.
    local render_tmp="$recorder_broker_dir/.config.js.render.$$"
    local ri=2
    while [ -e "$render_tmp" ] || [ -L "$render_tmp" ]; do
        render_tmp="$recorder_broker_dir/.config.js.render.$$.$ri"
        ri=$((ri + 1))
    done
    if ! owntracks_render_frontend_config current > "$render_tmp"; then
        ynh_safe_rm "$render_tmp"
        ynh_print_warn "The frontend config could not be rendered; the existing configuration was left in place."
        return 1
    fi
    # Work on a root-private snapshot of the deployed config. A snapshot
    # already inside the root-controlled directory (the pre-refresh upgrade
    # snapshot — possibly the only surviving copy) is used directly, without
    # a second copy, so it is never put at risk again. Otherwise the
    # deployed file is read exactly once through the bounded, symlink- and
    # FIFO-safe copy into a per-run unique root-private file; if that read
    # fails, nothing is modified and a non-zero status is returned so the
    # caller can abort safely.
    local snap=""
    case "$examine" in
        "$recorder_broker_dir"/*)
            [ -e "$examine" ] && snap="$examine"
            ;;
        *)
            if [ -e "$examine" ]; then
                snap="$recorder_broker_dir/.config.js.examine.$$"
                local i=2
                while [ -e "$snap" ] || [ -L "$snap" ]; do
                    snap="$recorder_broker_dir/.config.js.examine.$$.$i"
                    i=$((i + 1))
                done
                if ! owntracks_safe_copy_to_etc "$examine" "$snap"; then
                    ynh_safe_rm "$snap"
                    ynh_safe_rm "$render_tmp"
                    ynh_print_warn "A customized frontend config could not be read safely (unexpected file type or size); it will be replaced by the generated configuration."
                    return 1
                fi
            fi
            ;;
    esac
    if [ -n "$snap" ] && [ -s "$snap" ] \
        && [ "$(cat "$snap")" != "$(owntracks_render_frontend_config current "$rdomain" "$rpath")" ] \
        && [ "$(cat "$snap")" != "$(owntracks_render_frontend_config legacy "$rdomain" "$rpath")" ]; then
        local bak="$recorder_broker_dir/config.js.customized.bak" i=2
        while [ -e "$bak" ] || [ -L "$bak" ]; do
            bak="$recorder_broker_dir/config.js.customized.bak.$i"
            i=$((i + 1))
        done
        # Rename inside the root-only directory: atomic, race-free, and it
        # never follows a link. Checked explicitly (a failure inside this
        # helper must not be masked by the caller's conditional context):
        # on failure the state snapshot is preserved — it may be the only
        # copy — and the caller aborts.
        if ! mv -f "$snap" "$bak"; then
            ynh_safe_rm "$render_tmp"
            ynh_print_warn "The customized frontend config backup failed; the state snapshot was kept at $snap."
            return 1
        fi
        ynh_print_warn "A customized frontend config was backed up to $bak (root-only). Merge the settings you want into $install_dir/www/config/config.local.js — that file is preserved across upgrades."
    elif [ -n "$snap" ]; then
        # Not customized: the snapshot is consumed on success, whether it
        # was created here or provided by the caller (which already treats
        # it as consumed), leaving no working files behind.
        ynh_safe_rm "$snap"
    fi
    # Install the rendered configuration through the anchored, fd-based
    # mechanism above — ynh_config_add and any path-based chmod/chown on
    # the live config.js are deliberately not used (a root metadata write
    # through an app-writable symlink would be raceable). A failure is
    # propagated explicitly so callers can abort before switching anything;
    # the atomic replace leaves the previous configuration in place.
    if ! owntracks_install_rendered_frontend_config "$render_tmp" "$cfg"; then
        ynh_safe_rm "$render_tmp"
        ynh_print_warn "The generated frontend config could not be installed safely; the previous configuration was left in place."
        return 1
    fi
    ynh_safe_rm "$render_tmp"
    # Non-fatal: an unnormalizable admin override is left untouched with a
    # warning (it is the admin's file).
    if ! owntracks_fix_frontend_local_override; then
        ynh_print_warn "The admin override www/config/config.local.js could not be normalized for the web server; adjust its permissions manually (0640, group www-data)."
    fi
}
