#!/usr/bin/env bash
# Revision 2: accept LTS releases, validate a correctly named desktop file,
# and reuse a verified archive from a retained staging directory.
# Paste this entire block into a terminal, or execute this file with Bash.
if bash -s -- "$@" <<'BLENDER_INSTALLER'
set -Eeuo pipefail
umask 022
APP=blender
ROOT="$HOME/.Applications/Blender/stable"
TARGET="$ROOT/blender"
LEGACY="$ROOT/blender-stable-baseline"
DESKTOP="${XDG_DATA_HOME:-$HOME/.local/share}/applications/blender.desktop"
LINK=/usr/local/bin/blender
CACHE="${XDG_CACHE_HOME:-$HOME/.cache}/blender"
LOG="$CACHE/installer.log"
mkdir -p "$CACHE" || exit 1
printf 'Installer log: %s\n' "$LOG"
exec > >(tee -a "$LOG") 2>&1
log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }
FORCE=0; DRY=0; CHECK=0; SYSTEM=1; PIN=''; REUSE=''
META=''; WORK=''; BACKUP=''; OLD_DESKTOP=''; DESKTOP_CHANGED=0; PROMOTED=0; DONE=0; KEEP=''; DESKTOP_TMP=''
cleanup() {
    local rc=$?
    trap - EXIT ERR INT TERM
    set +e
    if (( rc != 0 && DONE == 0 )); then
        if (( DESKTOP_CHANGED )); then
            if [[ -n "$OLD_DESKTOP" ]]; then
                mv -Tf -- "$OLD_DESKTOP" "$DESKTOP" || log "Restore desktop manually: $OLD_DESKTOP"
            else
                rm -f -- "$DESKTOP"
            fi
        fi
        if (( PROMOTED )) && [[ -e "$TARGET" ]]; then
            mv -T -- "$TARGET" "$WORK/failed-install" || log "Could not move failed installation: $TARGET"
        fi
        if [[ -n "$BACKUP" && -e "$BACKUP" ]]; then
            if [[ ! -e "$TARGET" && ! -L "$TARGET" ]]; then
                mv -T -- "$BACKUP" "$TARGET" && log 'Previous installation restored.' || log "Restore manually from: $BACKUP"
            else
                log "Previous installation preserved at: $BACKUP"
            fi
        fi
    fi
    if [[ -n "$DESKTOP_TMP" && -d "$DESKTOP_TMP" ]]; then rm -rf -- "$DESKTOP_TMP"; fi
    if [[ -n "$KEEP" ]]; then kill "$KEEP" 2>/dev/null; wait "$KEEP" 2>/dev/null; fi
    if [[ -n "$WORK" && -d "$WORK" ]]; then
        if (( rc == 0 )); then rm -rf -- "$WORK"; else log "Diagnostic staging retained: $WORK"; fi
    fi
    if [[ -n "$META" && -d "$META" ]]; then
        if (( rc == 0 )); then rm -rf -- "$META"; else log "Release diagnostics retained: $META"; fi
    fi
    log "Exit status: $rc. Log: $LOG"
    exit "$rc"
}
trap cleanup EXIT
trap 'rc=$?; log "ERROR: line $LINENO (exit $rc): $BASH_COMMAND"; exit "$rc"' ERR
trap 'exit 130' INT
trap 'exit 143' TERM
log 'Starting Blender installer'
while (( $# )); do
    case "$1" in
        --force) FORCE=1;;
        --dry-run) DRY=1;;
        --check) CHECK=1;;
        --no-system-link) SYSTEM=0;;
        --version) shift; [[ $# -gt 0 ]] || die 'Missing version'; PIN="$1"; [[ "$PIN" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die 'Invalid version';;
        --reuse-staging) shift; [[ $# -gt 0 ]] || die 'Missing staging directory'; REUSE="$1";;
        --help|-h) printf '%s\n' 'Options: --force --dry-run --check --no-system-link --version X.Y.Z --reuse-staging DIRECTORY (requires --version)'; exit 0;;
        *) die "Unknown option: $1";;
    esac
    shift
done
[[ -z "$REUSE" || -n "$PIN" ]] || die '--reuse-staging requires --version X.Y.Z'
[[ $EUID != 0 ]] || die 'Run as your normal user, not root.'
[[ $(uname -s) == Linux && $(uname -m) == x86_64 ]] || die 'This installer supports Linux x86_64 only.'
for cmd in curl grep sort awk sed sha256sum tar xz timeout flock mktemp tee readlink realpath mv cp; do
    command -v "$cmd" >/dev/null || die "Missing command: $cmd"
done
log "PATH=$PATH; shell=${SHELL:-unknown}; kernel=$(uname -r); user=$(id)"
[[ ! -r /etc/os-release ]] || cat /etc/os-release
if [[ ! -e "$TARGET" && ! -L "$TARGET" && -d "$LEGACY" ]]; then TARGET="$LEGACY"; fi
if [[ -d "$ROOT/blender" && -d "$LEGACY" ]]; then log "WARNING: both install trees exist; using $TARGET and leaving the other untouched."; fi
[[ ! -L "$TARGET" ]] || die "Install target is a symlink: $TARGET"
[[ ! -e "$TARGET" || -d "$TARGET" ]] || die "Install target is not a directory: $TARGET"
BIN="$TARGET/blender"
log "Target: $TARGET; desktop: $DESKTOP"
exec 9>"$CACHE/installer.lock"
flock -n 9 || die 'Another installer is running.'
# Request sudo before any network operations, only if the system link needs work.
NEED_LINK=0
if (( SYSTEM )); then
    if [[ -L "$LINK" ]]; then
        case "$(readlink -f -- "$LINK" || readlink -- "$LINK" || true)" in
            "$BIN") ;;
            "$ROOT/blender/blender"|"$LEGACY/blender") NEED_LINK=1;;
            *) log "WARNING: unrelated system link left unchanged: $LINK";;
        esac
    elif [[ -e "$LINK" ]]; then log "WARNING: existing system executable left unchanged: $LINK"
    else NEED_LINK=1; fi
fi
if (( NEED_LINK && ! DRY && ! CHECK )); then
    command -v sudo >/dev/null || die 'sudo is unavailable; use --no-system-link.'
    log 'Requesting administrative credentials now, before downloading.'
    sudo -v </dev/tty || die 'Could not authenticate with sudo.'
    ( trap - EXIT ERR INT TERM; while sleep 30; do sudo -n -v || exit 1; done ) </dev/null >/dev/null 2>&1 9>&- & KEEP=$!
fi
fetch() {
    local path=$1 out=$2 host
    local -a display=(--silent --show-error)
    if [[ "$path" == *.tar.xz ]]; then display=(--progress-bar --show-error); fi
    for host in https://download.blender.org https://mirror.blender.org; do
        log "Fetching $host/release/$path"
        if curl --fail --location "${display[@]}" --retry 2 --connect-timeout 15 --max-time 1800 --output "$out.part" "$host/release/$path"; then
            mv -f -- "$out.part" "$out"; return 0
        fi
        log "WARNING: fetch failed from $host"
    done
    return 1
}
# Metadata only goes in the cache; dry-run/check never modify the installation.
META=$(mktemp -d "$CACHE/metadata.XXXXXXXX")
if [[ -z "$PIN" ]]; then
    fetch '' "$META/index" || die 'Cannot retrieve the official release index.'
    families=$(grep -oE 'Blender[0-9]+\.[0-9]+/' "$META/index" | sort -Vu | sort -Vr) || die 'No release families found.'
    VERSION=''
    while IFS= read -r family; do
        fetch "$family" "$META/family" || die "Cannot inspect $family; refusing to select an older release."
        candidates=$(grep -oE 'blender-[0-9]+\.[0-9]+\.[0-9]+-linux-x64\.tar\.xz' "$META/family" | sort -Vu || true)
        [[ -n "$candidates" ]] || continue
        VERSION=$(printf '%s\n' "$candidates" | tail -n 1 | sed -E 's/^blender-([0-9]+\.[0-9]+\.[0-9]+)-linux-x64\.tar\.xz$/\1/')
        [[ "$family" == "Blender${VERSION%.*}/" ]] || die 'Release family and archive disagree.'
        break
    done <<< "$families"
    [[ -n "$VERSION" ]] || die 'No stable Linux x64 archive found.'
else VERSION="$PIN"; fi
log "Selected stable version: $VERSION"
probe_version() {
    local output v
    [[ -x "$1" ]] || return 1
    if ! output=$(timeout 30 "$1" --version 2>&1); then log "Version probe failed: $output"; return 1; fi
    v=$(printf '%s\n' "$output" | awk '/^Blender [0-9]+\.[0-9]+\.[0-9]+([[:space:]]+LTS)?[[:space:]]*$/ {print $2; exit}')
    # Permit LTS and trailing whitespace but not alpha/beta/RC suffixes.
    if [[ -z "$v" ]]; then log "Unrecognized or non-stable version: $output"; return 1; fi
    printf '%s\n' "$v"
}
smoke() {
    local output
    if ! output=$(timeout 120 "$1" --background --factory-startup --disable-autoexec --python-exit-code 17 --python-expr 'import bpy; print("BLENDER_INSTALL_SMOKE_OK")' 2>&1); then log "Runtime probe failed: $output"; return 1; fi
    if [[ "$output" != *BLENDER_INSTALL_SMOKE_OK* ]]; then log "Runtime marker absent: $output"; return 1; fi
    log 'Background startup and Python probe passed.'
}
CURRENT=$(probe_version "$BIN") || CURRENT=''
log "Installed stable version: ${CURRENT:-missing, broken or prerelease}"
INSTALL=1
if [[ "$CURRENT" == "$VERSION" ]] && (( ! FORCE )); then
    if smoke "$BIN"; then INSTALL=0; fi
fi
if [[ -n "$CURRENT" && -z "$PIN" && "$CURRENT" != "$VERSION" ]]; then
    highest=$(printf '%s\n' "$CURRENT" "$VERSION" | sort -V | tail -n 1)
    [[ "$highest" == "$VERSION" ]] || die 'Installed release is newer than upstream result; refusing automatic downgrade.'
fi
if (( INSTALL )); then log 'Decision: clean installation required.'; else log 'Decision: healthy and current; no archive download or reinstall.'; fi
if (( DRY || CHECK )); then log 'Inspection complete; no application files changed.'; exit 0; fi
mkdir -p "$ROOT" "$(dirname "$DESKTOP")"
WORK=$(mktemp -d "$ROOT/.blender-install.XXXXXXXX")
if (( INSTALL )); then
    ARCHIVE="blender-$VERSION-linux-x64.tar.xz"
    FAMILY="Blender${VERSION%.*}"
    if [[ -n "$REUSE" ]]; then
        REUSE=$(realpath -e -- "$REUSE") || die 'Retained staging directory not found.'
        [[ -d "$REUSE" && "$REUSE" == "$ROOT"/.blender-install.* && -O "$REUSE" ]] || die 'Reuse requires an owned installer staging directory under the install root.'
        [[ -f "$REUSE/checksums" && ! -L "$REUSE/checksums" && -f "$REUSE/$ARCHIVE" && ! -L "$REUSE/$ARCHIVE" ]] || die 'Retained checksum or archive missing. Run without --reuse-staging to download again.'
        log "Reusing retained archive and previously downloaded checksum: $REUSE"
        cp -- "$REUSE/checksums" "$WORK/checksums"
        cp --reflink=auto -- "$REUSE/$ARCHIVE" "$WORK/$ARCHIVE"
    else
        fetch "$FAMILY/blender-$VERSION.sha256" "$WORK/checksums" || die 'Checksum download failed.'
    fi
    EXPECTED=$(awk -v name="$ARCHIVE" '{f=$2; sub(/^\*/,"",f); if(f==name) print $1}' "$WORK/checksums")
    [[ "$EXPECTED" =~ ^[[:xdigit:]]{64}$ ]] || die "Missing or ambiguous SHA256 for $ARCHIVE"
    if [[ -z "$REUSE" ]]; then
        fetch "$FAMILY/$ARCHIVE" "$WORK/$ARCHIVE" || die 'Archive download failed.'
    fi
    printf '%s  %s\n' "$EXPECTED" "$WORK/$ARCHIVE" | sha256sum -c - || die 'Archive checksum mismatch.' 
    log 'Extracting into an empty staging directory.'
    mkdir "$WORK/extract"
    tar -xJf "$WORK/$ARCHIVE" -C "$WORK/extract" --no-same-owner --no-same-permissions
    STAGED="$WORK/extract/blender-$VERSION-linux-x64"
    [[ -d "$STAGED" && ! -L "$STAGED" ]] || die 'Expected archive root missing.'
    [[ $(probe_version "$STAGED/blender") == "$VERSION" ]] || die 'Staged version verification failed.'
    smoke "$STAGED/blender" || die 'Staged Blender cannot start. Old installation untouched.'
    if [[ -d "$TARGET" ]]; then
        BACKUP="$ROOT/$(basename "$TARGET").backup-$(date +%Y%m%d-%H%M%S)-$$"
        log "Preserving previous installation: $BACKUP"
        mv -T -- "$TARGET" "$BACKUP"
    fi
    mv -T -- "$STAGED" "$TARGET"; PROMOTED=1
    [[ $(probe_version "$BIN") == "$VERSION" ]] || die 'Final version verification failed.'
    smoke "$BIN" || die 'Final startup verification failed.'
fi
# Write a desktop entry without shell-style environment assignments.
ICON=blender
for candidate in "$TARGET/blender.svg" "$TARGET/blender.png" "$TARGET/blender-symbolic.svg"; do
    if [[ -f "$candidate" ]]; then ICON="$candidate"; break; fi
done
# Escape desktop Exec quoting, not Bash quoting; percent is a desktop field code.
[[ "$BIN" != *$'\n'* && "$BIN" != *$'\r'* && "$BIN" != *'"'* && "$BIN" != *'\'* && "$BIN" != *'$'* && "$BIN" != *'`'* ]] || die 'Unsupported special character in executable path.'
EXEC_PATH=${BIN//%/%%}
if [[ -e "$DESKTOP" || -L "$DESKTOP" ]]; then
    OLD_DESKTOP="$CACHE/desktop-backup-$(date +%Y%m%d-%H%M%S)-$$"; cp -a -- "$DESKTOP" "$OLD_DESKTOP"
    log "Previous desktop entry preserved: $OLD_DESKTOP"
fi
DESKTOP_TMP=$(mktemp -d "$(dirname "$DESKTOP")/.blender-entry.XXXXXXXX")
NEW_DESKTOP="$DESKTOP_TMP/blender.desktop"
cat > "$NEW_DESKTOP" <<EOF
[Desktop Entry]
Type=Application
Name=Blender
Comment=3D creation suite
Exec="$EXEC_PATH" %F
Icon=$ICON
Terminal=false
Categories=Graphics;3DGraphics;
MimeType=application/x-blender;
StartupNotify=true
EOF
chmod 644 "$NEW_DESKTOP"
if command -v desktop-file-validate >/dev/null; then desktop-file-validate "$NEW_DESKTOP"; fi
mv -Tf -- "$NEW_DESKTOP" "$DESKTOP"; DESKTOP_CHANGED=1
if (( NEED_LINK )); then
    sudo -n ln -sfnT -- "$BIN" "$LINK" || die 'System link update failed; sudo will not prompt again.'
fi
DONE=1
if command -v update-desktop-database >/dev/null; then update-desktop-database "$(dirname "$DESKTOP")" || log 'WARNING: desktop database refresh failed.'; fi
log "SUCCESS: Blender $VERSION; executable: $BIN; desktop: $DESKTOP; icon: $ICON"
if [[ -n "$BACKUP" ]]; then log "Previous installation retained: $BACKUP"; fi
BLENDER_INSTALLER
then
    :
else
    installer_status=$?
    printf '\nInstaller failed (exit %s). See the log path printed above.\n' "$installer_status" >&2
    # Keep the interactive terminal open, but report failure when run as a file.
    if [[ $- != *i* ]]; then exit "$installer_status"; fi
fi
