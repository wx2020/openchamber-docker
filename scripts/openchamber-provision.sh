#!/bin/sh
# Idempotent provision runner for the OpenChamber container.
#
# Replays scripts from the image's provision directory and then from the
# user-managed persistent provision directory, in filename order:
#   builtin: /usr/local/share/openchamber/provision.d/*.sh  (baked into image)
#   local:   /home/openchamber/.config/provision.d/*.sh      (persist volume,
#            symlinked by openchamber-bootstrap via persist.map)
#
# A script that exits 0 is recorded by content hash under the provision state
# directory (inside the persist volume), so it is skipped while unchanged and
# re-run automatically when its content changes. Failed scripts are not
# recorded and are retried on the next run. Shell scripts do not need the
# executable bit: bash shebangs use bash, everything else uses sh.
#
# Usage:
#   openchamber-provision                 run pending/changed scripts
#   openchamber-provision --check         report pending vs up-to-date (no exec)
#   openchamber-provision --force         re-run every script ignoring markers
#
# Environment overrides:
#   OPENCHAMBER_PERSIST_DIR               persist volume root
#   OPENCHAMBER_PROVISION_BUILTIN_DIR     builtin script dir
#   OPENCHAMBER_PROVISION_LOCAL_DIR       persistent script dir
#   OPENCHAMBER_PROVISION_STATE_DIR       marker dir (default <persist>/.provision-state)
#   OPENCHAMBER_PROVISION_TIMEOUT         per-script timeout seconds, 0 disables (default 300)
set -u

MODE="run"
FORCE=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --check) MODE="check" ;;
    --force) FORCE=1 ;;
    -h|--help)
      sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      printf 'openchamber-provision: unknown argument: %s (try --help)\n' "$1" >&2
      exit 2
      ;;
  esac
  shift
done

PERSIST_DIR="${OPENCHAMBER_PERSIST_DIR:-/home/openchamber/.config/persist}"
BUILTIN_DIR="${OPENCHAMBER_PROVISION_BUILTIN_DIR:-/usr/local/share/openchamber/provision.d}"
LOCAL_DIR="${OPENCHAMBER_PROVISION_LOCAL_DIR:-/home/openchamber/.config/provision.d}"
if [ -n "${OPENCHAMBER_PROVISION_STATE_DIR:-}" ]; then
  STATE_DIR="$OPENCHAMBER_PROVISION_STATE_DIR"
elif [ -d "$PERSIST_DIR" ]; then
  STATE_DIR="${PERSIST_DIR}/.provision-state"
else
  STATE_DIR="${TMPDIR:-/tmp}/openchamber-provision-state"
fi
TIMEOUT="${OPENCHAMBER_PROVISION_TIMEOUT:-300}"
RUN_CWD="/home/openchamber"
[ -d "$RUN_CWD" ] || RUN_CWD="/"

pending=0
up_to_date=0
ran=0
skipped=0
failed=0

printf 'openchamber-provision: builtin=%s local=%s state=%s\n' "$BUILTIN_DIR" "$LOCAL_DIR" "$STATE_DIR"

if [ "$MODE" = "run" ]; then
  if ! mkdir -p "$STATE_DIR" 2>/dev/null; then
    printf 'openchamber-provision: warning: cannot create state dir %s; scripts will run on every start\n' "$STATE_DIR" >&2
    STATE_DIR=""
  fi
fi

file_hash() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" 2>/dev/null | cut -d' ' -f1
  elif command -v cksum >/dev/null 2>&1; then
    cksum "$1" 2>/dev/null | tr ' ' '-'
  else
    wc -c < "$1" 2>/dev/null | tr -d ' '
  fi
}

run_script() {
  _rs_script="$1"
  _rs_source="$2"
  _rs_name="$3"
  _rs_interp=""
  if [ ! -x "$_rs_script" ]; then
    _rs_first="$(sed -n '1p' "$_rs_script" 2>/dev/null || true)"
    case "$_rs_first" in
      '#!'*bash*) _rs_interp="bash" ;;
      '#!'*python*) _rs_interp="python3" ;;
      *) _rs_interp="sh" ;;
    esac
  fi
  (
    cd "$RUN_CWD" 2>/dev/null || cd /
    export OPENCHAMBER_PROVISION_SOURCE="$_rs_source"
    export OPENCHAMBER_PROVISION_NAME="$_rs_name"
    if command -v timeout >/dev/null 2>&1 && [ "$TIMEOUT" -gt 0 ] 2>/dev/null; then
      if [ -n "$_rs_interp" ]; then
        exec timeout "$TIMEOUT" "$_rs_interp" "$_rs_script"
      else
        exec timeout "$TIMEOUT" "$_rs_script"
      fi
    else
      if [ -n "$_rs_interp" ]; then
        exec "$_rs_interp" "$_rs_script"
      else
        exec "$_rs_script"
      fi
    fi
  )
}

process_dir() {
  _pd_dir="$1"
  _pd_source="$2"
  if [ ! -d "$_pd_dir" ]; then
    return 0
  fi
  for _pd_script in "$_pd_dir"/*.sh; do
    [ -f "$_pd_script" ] || continue
    _pd_base="$(basename "$_pd_script")"
    _pd_hash="$(file_hash "$_pd_script")"
    _pd_marker=""
    if [ -n "$STATE_DIR" ]; then
      _pd_marker="${STATE_DIR}/${_pd_source}__${_pd_base}.sha256"
    fi
    _pd_recorded=""
    if [ -n "$_pd_marker" ] && [ -r "$_pd_marker" ]; then
      _pd_recorded="$(cat "$_pd_marker" 2>/dev/null || true)"
    fi
    if [ "$FORCE" -eq 0 ] && [ -n "$_pd_hash" ] && [ "$_pd_recorded" = "$_pd_hash" ]; then
      up_to_date=$((up_to_date + 1))
      if [ "$MODE" = "check" ]; then
        printf '[up-to-date] %s:%s (%s)\n' "$_pd_source" "$_pd_base" "$_pd_script"
      else
        skipped=$((skipped + 1))
        printf '[skip] %s:%s (unchanged)\n' "$_pd_source" "$_pd_base"
      fi
      continue
    fi

    if [ "$MODE" = "check" ]; then
      pending=$((pending + 1))
      printf '[pending] %s:%s (%s)\n' "$_pd_source" "$_pd_base" "$_pd_script"
      continue
    fi

    printf '[run] %s:%s (%s)\n' "$_pd_source" "$_pd_base" "$_pd_script"
    if run_script "$_pd_script" "$_pd_source" "$_pd_base"; then
      ran=$((ran + 1))
      if [ -n "$_pd_marker" ] && [ -n "$_pd_hash" ]; then
        if printf '%s\n' "$_pd_hash" > "${_pd_marker}.tmp" 2>/dev/null && mv "${_pd_marker}.tmp" "$_pd_marker" 2>/dev/null; then
          :
        else
          rm -f "${_pd_marker}.tmp" 2>/dev/null || true
          printf 'openchamber-provision: warning: could not record marker for %s:%s\n' "$_pd_source" "$_pd_base" >&2
        fi
      fi
    else
      _rc=$?
      failed=$((failed + 1))
      printf '[FAIL] %s:%s exited with status %s\n' "$_pd_source" "$_pd_base" "$_rc" >&2
      # Do not leave a stale success marker behind (e.g. after --force).
      [ -n "$_pd_marker" ] && rm -f "$_pd_marker" 2>/dev/null || true
    fi
  done
}

process_dir "$BUILTIN_DIR" "builtin"
process_dir "$LOCAL_DIR" "local"

if [ "$MODE" = "check" ]; then
  printf 'provision-check: pending=%s up-to-date=%s\n' "$pending" "$up_to_date"
  exit 0
fi

printf 'provision: ran=%s skipped=%s failed=%s\n' "$ran" "$skipped" "$failed"
if [ "$failed" -gt 0 ]; then
  exit 1
fi
exit 0
