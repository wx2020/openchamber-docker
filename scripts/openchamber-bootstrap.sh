#!/bin/sh
# OpenChamber container bootstrap (called by the image entrypoint before the
# server starts; best-effort, never blocks startup).
#
#   1. Link persistent state paths listed in persist.map into the mounted
#      persist volume (/home/openchamber/.config/persist), migrating existing
#      real paths on first run and pre-creating targets for new paths.
#   2. Replay idempotent provision scripts (openchamber-provision).
#   3. Print a compact self-check summary (openchamber-doctor --quick).
#
# Environment overrides (mainly for tests):
#   OPENCHAMBER_PERSIST_DIR   persist volume root  [default /home/openchamber/.config/persist]
#   OPENCHAMBER_PERSIST_MAP   map file             [default /usr/local/share/openchamber/persist.map]
set -u

PERSIST_DIR="${OPENCHAMBER_PERSIST_DIR:-/home/openchamber/.config/persist}"
PERSIST_MAP="${OPENCHAMBER_PERSIST_MAP:-/usr/local/share/openchamber/persist.map}"

log() { printf '[bootstrap] %s\n' "$*"; }
warn() { printf '[bootstrap] warning: %s\n' "$*" >&2; }

# True when <path> is itself a mount point (dedicated volume). Bind-mounted
# directories keep their own path in field 5 of /proc/self/mountinfo.
is_mount() {
  _mi_target="$1"
  [ -r /proc/self/mountinfo ] || return 1
  while IFS=' ' read -r _mi_id _mi_parent _mi_dev _mi_root _mi_mp _mi_rest; do
    if [ "$_mi_mp" = "$_mi_target" ]; then
      return 0
    fi
  done < /proc/self/mountinfo
  return 1
}

links_ok=0
links_created=0
links_migrated=0
links_mounted=0
links_skipped=0
links_failed=0

# prepare_persist_target <persist path> <dir|file>
# Creates the parent directory; for kind=dir also creates the target directory
# (mode 700). For kind=file the file itself is NOT pre-created: the symlink is
# allowed to dangle until the tool first writes, so a read before that behaves
# exactly like a missing config file, while writes land in persist.
prepare_persist_target() {
  _pt_path="$1"
  _pt_kind="$2"
  if ! mkdir -p "$(dirname "$_pt_path")" 2>/dev/null; then
    warn "cannot create parent directory for ${_pt_path}"
    return 1
  fi
  if [ "$_pt_kind" = "dir" ] && [ ! -d "$_pt_path" ]; then
    if ! mkdir -p "$_pt_path" 2>/dev/null; then
      warn "cannot create ${_pt_path}"
      return 1
    fi
    chmod 700 "$_pt_path" 2>/dev/null || true
  fi
  return 0
}

# link_entry <container path> <relative name> <dir|file>
link_entry() {
  _le_path="$1"
  _le_rel="$2"
  _le_kind="$3"
  _le_persist="${PERSIST_DIR}/${_le_rel}"

  case "$_le_rel" in
    ''|/*|*..*)
      warn "invalid persist name '${_le_rel}' for ${_le_path}"
      links_failed=$((links_failed + 1))
      return 0
      ;;
  esac
  case "$_le_kind" in
    dir|file) ;;
    *)
      warn "invalid kind '${_le_kind}' for ${_le_path} (expected dir or file)"
      links_failed=$((links_failed + 1))
      return 0
      ;;
  esac

  # Parent not writable by the current user (e.g. /root when running as uid
  # 1000): skip quietly instead of warning on every start.
  _le_parent="$(dirname "$_le_path")"
  if [ ! -L "$_le_path" ] && [ -d "$_le_parent" ] && [ ! -w "$_le_parent" ]; then
    log "persist: skipping ${_le_path} (${_le_parent} is not writable by this user)"
    links_skipped=$((links_skipped + 1))
    return 0
  fi

  # 1) Already a symlink: confirm it points into the persist volume.
  if [ -L "$_le_path" ]; then
    _le_current="$(readlink "$_le_path" 2>/dev/null || true)"
    _le_match=0
    if [ "$_le_current" = "$_le_persist" ]; then
      _le_match=1
    else
      _le_resolved="$(readlink -f "$_le_path" 2>/dev/null || true)"
      _le_resolved_persist="$(readlink -f "$_le_persist" 2>/dev/null || printf '%s' "$_le_persist")"
      if [ -n "$_le_resolved" ] && [ "$_le_resolved" = "$_le_resolved_persist" ]; then
        _le_match=1
      fi
    fi
    if [ "$_le_match" -eq 1 ]; then
      if [ "$_le_kind" = "dir" ] && [ ! -e "$_le_persist" ] && [ ! -L "$_le_persist" ]; then
        prepare_persist_target "$_le_persist" "$_le_kind" || {
          links_failed=$((links_failed + 1))
          return 0
        }
        log "persist: recreated missing target ${_le_persist} for ${_le_path}"
      fi
      links_ok=$((links_ok + 1))
    else
      warn "${_le_path} is a symlink to '${_le_current}', expected '${_le_persist}'; leaving untouched"
      links_failed=$((links_failed + 1))
    fi
    return 0
  fi

  # 2) Real path exists.
  if [ -e "$_le_path" ]; then
    if is_mount "$_le_path"; then
      log "persist: ${_le_path} is a mount point; leaving untouched"
      links_mounted=$((links_mounted + 1))
      return 0
    fi
    if [ ! -e "$_le_persist" ] && [ ! -L "$_le_persist" ]; then
      # First-run migration: copy existing content into persist, then swap in
      # a symlink. If the final swap fails the data still lives in persist.
      if ! mkdir -p "$(dirname "$_le_persist")" 2>/dev/null; then
        warn "cannot create $(dirname "$_le_persist") for ${_le_path}; leaving untouched"
        links_failed=$((links_failed + 1))
        return 0
      fi
      if ! cp -a "$_le_path" "$_le_persist" 2>/dev/null; then
        warn "failed to copy ${_le_path} into ${_le_persist}; leaving untouched"
        links_failed=$((links_failed + 1))
        return 0
      fi
      if rm -rf "$_le_path" 2>/dev/null && ln -s "$_le_persist" "$_le_path" 2>/dev/null; then
        log "persist: migrated ${_le_path} -> ${_le_persist}"
        links_migrated=$((links_migrated + 1))
      else
        warn "copied ${_le_path} to ${_le_persist} but could not replace ${_le_path} with a symlink; data preserved"
        links_failed=$((links_failed + 1))
      fi
      return 0
    fi
    warn "both ${_le_path} and ${_le_persist} exist; leaving the real path untouched (persist copy kept)"
    links_failed=$((links_failed + 1))
    return 0
  fi

  # 3) Path absent: make sure the persist target exists (directories are
  #    created; files stay absent until first write), then symlink so any
  #    runtime writes land directly in the persistent volume.
  prepare_persist_target "$_le_persist" "$_le_kind" || {
    links_failed=$((links_failed + 1))
    return 0
  }
  if ! mkdir -p "$(dirname "$_le_path")" 2>/dev/null; then
    warn "cannot create parent directory for ${_le_path}"
    links_failed=$((links_failed + 1))
    return 0
  fi
  if ln -s "$_le_persist" "$_le_path" 2>/dev/null; then
    log "persist: linked ${_le_path} -> ${_le_persist}"
    links_created=$((links_created + 1))
  else
    warn "cannot create symlink ${_le_path} -> ${_le_persist} (insufficient permissions?)"
    links_failed=$((links_failed + 1))
  fi
  return 0
}

if [ ! -f "$PERSIST_MAP" ]; then
  warn "persist map not found at ${PERSIST_MAP}; skipping state linking"
elif [ ! -d "$PERSIST_DIR" ]; then
  warn "persist volume not mounted at ${PERSIST_DIR}; skipping state linking (add ./data/persist:/home/openchamber/.config/persist to compose)"
else
  _tab="$(printf '\t')"
  while IFS="$_tab" read -r _path _rel _kind; do
    _path="$(printf '%s' "${_path:-}" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    case "$_path" in
      ''|'#'*) continue ;;
    esac
    _rel="$(printf '%s' "${_rel:-}" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    _kind="$(printf '%s' "${_kind:-}" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    [ -n "$_kind" ] || _kind="dir"
    link_entry "$_path" "$_rel" "$_kind"
  done < "$PERSIST_MAP"
  log "persist: ok=${links_ok} created=${links_created} migrated=${links_migrated} mounted=${links_mounted} skipped=${links_skipped} warnings=${links_failed}"
fi

# Replay idempotent provision scripts. Failures are reported but never block
# the server from starting.
if command -v openchamber-provision >/dev/null 2>&1; then
  openchamber-provision || warn "openchamber-provision reported failures (continuing startup)"
else
  warn "openchamber-provision not found on PATH; skipping provision scripts"
fi

# Compact self-check: only warnings/failures are printed in --quick mode.
if command -v openchamber-doctor >/dev/null 2>&1; then
  openchamber-doctor --quick || warn "openchamber-doctor reported failures (run 'openchamber-doctor' for details; continuing startup)"
else
  warn "openchamber-doctor not found on PATH; skipping self-check"
fi

exit 0
