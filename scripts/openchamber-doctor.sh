#!/bin/sh
# OpenChamber container self-check.
#
# Verifies the pieces that container rebuilds used to lose:
#   * bundled toolchain commands listed in /home/openchamber/.toolchain-versions
#     (and hcloud with its recorded version file) are present and runnable;
#   * every persist.map entry is a symlink into the persist volume (mount points
#     already covered by dedicated compose volumes are accepted);
#   * provision scripts are not pending;
#   * common credential files are in place (existence only, contents are never
#     read or printed).
#
# Usage:
#   openchamber-doctor            full check, prints OK/WARN/FAIL lines
#   openchamber-doctor --quick    startup check: skips version probes/credentials,
#                                 prints only WARN/FAIL lines plus summary
#   openchamber-doctor --help
#
# Exit code: 0 when there are no FAIL items, 1 otherwise.
set -u

QUICK=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --quick) QUICK=1 ;;
    -h|--help)
      sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      printf 'openchamber-doctor: unknown argument: %s (try --help)\n' "$1" >&2
      exit 2
      ;;
  esac
  shift
done

TOOLCHAIN_FILE="${OPENCHAMBER_TOOLCHAIN_FILE:-/home/openchamber/.toolchain-versions}"
HCLOUD_VERSION_FILE="${OPENCHAMBER_HCLOUD_VERSION_FILE:-/home/openchamber/.hcloud-version}"
PERSIST_DIR="${OPENCHAMBER_PERSIST_DIR:-/home/openchamber/.config/persist}"
PERSIST_MAP="${OPENCHAMBER_PERSIST_MAP:-/usr/local/share/openchamber/persist.map}"

OK=0
WARNINGS=0
FAILS=0

if [ "$QUICK" -eq 1 ]; then
  ok() { OK=$((OK + 1)); }
else
  ok() { OK=$((OK + 1)); printf '[ OK ] %s\n' "$*"; }
fi
warn() { WARNINGS=$((WARNINGS + 1)); printf '[WARN] %s\n' "$*"; }
fail() { FAILS=$((FAILS + 1)); printf '[FAIL] %s\n' "$*"; }

is_mount() {
  _dm_target="$1"
  [ -r /proc/self/mountinfo ] || return 1
  while IFS=' ' read -r _dm_id _dm_parent _dm_dev _dm_root _dm_mp _dm_rest; do
    if [ "$_dm_mp" = "$_dm_target" ]; then
      return 0
    fi
  done < /proc/self/mountinfo
  return 1
}

# check_command <key> <command> <version args or empty> [soft]
# soft=1 downgrades a failed version probe to WARN (command still exists); used
# for bundled tools whose runtime needs extra libraries CI does not smoke-run.
check_command() {
  _cc_key="$1"
  _cc_cmd="$2"
  _cc_args="$3"
  _cc_soft="${4:-0}"
  if ! command -v "$_cc_cmd" >/dev/null 2>&1; then
    fail "tool ${_cc_key}: command '${_cc_cmd}' not found on PATH"
    return 0
  fi
  _cc_path="$(command -v "$_cc_cmd" 2>/dev/null || true)"
  if [ "$QUICK" -eq 1 ] || [ -z "$_cc_args" ]; then
    ok "tool ${_cc_key}: ${_cc_path}"
    return 0
  fi
  # Word splitting of _cc_args is intentional (e.g. "version").
  if _cc_out="$("$_cc_cmd" $_cc_args 2>&1)"; then
    _cc_first="$(printf '%s\n' "$_cc_out" | sed -n '/[^[:space:]]/{p;q;}')"
    ok "tool ${_cc_key}: ${_cc_first:-$_cc_path}"
  elif [ "$_cc_soft" -eq 1 ]; then
    warn "tool ${_cc_key}: command present at ${_cc_path} but version probe failed (runtime libs missing?)"
  else
    fail "tool ${_cc_key}: command '${_cc_cmd}' exists but version probe failed"
  fi
}

# ---- 1. Bundled toolchain ------------------------------------------------
if [ ! -r "$TOOLCHAIN_FILE" ]; then
  fail "toolchain: ${TOOLCHAIN_FILE} missing or unreadable"
else
  while IFS='=' read -r _tc_key _tc_value; do
    [ -n "$_tc_key" ] || continue
    case "$_tc_key" in
      bun) check_command "$_tc_key" bun "--version" 1 ;;
      node) check_command "$_tc_key" node "--version" ;;
      python) check_command "$_tc_key" python3 "--version" ;;
      go) check_command "$_tc_key" go "version" ;;
      rust) check_command "$_tc_key" cargo "--version" 1 ;;
      gradle) check_command "$_tc_key" gradle "" ;;
      gh) check_command "$_tc_key" gh "--version" ;;
      tea) check_command "$_tc_key" tea "--version" ;;
      rea) check_command "$_tc_key" rea "--version" ;;
      jadx) check_command "$_tc_key" jadx "--version" ;;
      awscli) check_command "$_tc_key" aws "--version" ;;
      actionlint) check_command "$_tc_key" actionlint "-version" ;;
      opencode) check_command "$_tc_key" opencode "--version" ;;
      flutter)
        # flutter --version is slow and depends on its git tree; existence of
        # the command is the reliable startup check.
        check_command "$_tc_key" flutter ""
        if [ -x /opt/flutter/bin/flutter ]; then
          ok "tool flutter: /opt/flutter/bin/flutter present"
        else
          fail "tool flutter: /opt/flutter/bin/flutter missing or not executable"
        fi
        ;;
      java) check_command "$_tc_key" java "-version" 1 ;;
      dotnet) check_command "$_tc_key" dotnet "" ;;
      *)
        # android_*/piliplus_patch/* other metadata keys are not standalone
        # commands; ignore unknown keys so .toolchain-versions can grow freely.
        ;;
    esac
  done < "$TOOLCHAIN_FILE"

  if command -v hcloud >/dev/null 2>&1; then
    if [ -s "$HCLOUD_VERSION_FILE" ]; then
      _hc_ver="$(cat "$HCLOUD_VERSION_FILE" 2>/dev/null || true)"
      ok "tool hcloud: $(command -v hcloud) (recorded version ${_hc_ver})"
    else
      warn "tool hcloud: command present but ${HCLOUD_VERSION_FILE} missing or empty"
    fi
  else
    fail "tool hcloud: command not found on PATH"
  fi
fi

# ---- 2. Persistent state map ---------------------------------------------
if [ ! -d "$PERSIST_DIR" ]; then
  fail "persist: volume dir ${PERSIST_DIR} missing (mount ./data/persist:/home/openchamber/.config/persist; chown 1000:1000 data/persist)"
else
  ok "persist: volume dir ${PERSIST_DIR} present"
  if [ ! -r "$PERSIST_MAP" ]; then
    fail "persist: map ${PERSIST_MAP} missing or unreadable"
  else
    _tab="$(printf '\t')"
    while IFS="$_tab" read -r _pm_path _pm_rel _pm_kind; do
      _pm_path="$(printf '%s' "${_pm_path:-}" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
      case "$_pm_path" in
        ''|'#'*) continue ;;
      esac
      _pm_rel="$(printf '%s' "${_pm_rel:-}" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
      _pm_kind="$(printf '%s' "${_pm_kind:-}" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
      [ -n "$_pm_kind" ] || _pm_kind="dir"
      _pm_persist="${PERSIST_DIR}/${_pm_rel}"
      _pm_parent="$(dirname "$_pm_path")"
      if [ -L "$_pm_path" ]; then
        _pm_cur="$(readlink "$_pm_path" 2>/dev/null || true)"
        if [ "$_pm_cur" = "$_pm_persist" ]; then
          if [ -e "$_pm_persist" ] || [ -L "$_pm_persist" ]; then
            ok "persist ${_pm_path} -> ${_pm_rel}"
          elif [ "$_pm_kind" = "file" ]; then
            # Dangling file symlink is expected until the tool first writes.
            ok "persist ${_pm_path} -> ${_pm_rel} (file not written yet)"
          else
            warn "persist ${_pm_path} symlink is dangling (${_pm_persist} missing); run openchamber-bootstrap"
          fi
        else
          fail "persist ${_pm_path} points to '${_pm_cur}', expected '${_pm_persist}'"
        fi
      elif [ -e "$_pm_path" ]; then
        if is_mount "$_pm_path"; then
          ok "persist ${_pm_path} is a dedicated mount point (managed outside persist.map)"
        elif [ -d "$_pm_parent" ] && [ ! -w "$_pm_parent" ]; then
          ok "persist ${_pm_path} skipped (${_pm_parent} not writable by this user)"
        else
          warn "persist ${_pm_path} is a real path not linked to persist; run openchamber-bootstrap to migrate"
        fi
      else
        if [ -d "$_pm_parent" ] && [ ! -w "$_pm_parent" ]; then
          ok "persist ${_pm_path} skipped (${_pm_parent} not writable by this user)"
        elif [ -e "$_pm_persist" ] || [ -L "$_pm_persist" ]; then
          fail "persist ${_pm_path} missing while ${_pm_persist} exists; run openchamber-bootstrap to recreate the link"
        else
          warn "persist ${_pm_path} not linked yet; run openchamber-bootstrap"
        fi
      fi
    done < "$PERSIST_MAP"
  fi
fi

# ---- 3. Provision scripts -------------------------------------------------
if command -v openchamber-provision >/dev/null 2>&1; then
  _prov_out="$(openchamber-provision --check 2>&1 || true)"
  _prov_summary="$(printf '%s\n' "$_prov_out" | grep '^provision-check:' | tail -n1 || true)"
  _prov_pending="$(printf '%s' "$_prov_summary" | sed -n 's/.*pending=\([0-9][0-9]*\).*/\1/p')"
  if [ -z "$_prov_summary" ]; then
    warn "provision: check did not return a summary"
  elif [ "${_prov_pending:-0}" -eq 0 ]; then
    ok "provision: ${_prov_summary#provision-check: }"
  else
    warn "provision: ${_prov_summary#provision-check: } (run openchamber-provision to apply)"
  fi
else
  warn "provision: openchamber-provision command not found"
fi

# ---- 4. Credential paths (existence only; contents never read) -----------
if [ "$QUICK" -eq 0 ]; then
  _check_credential() {
    if [ -e "$2" ]; then
      ok "credential ${1}: ${2} present"
    else
      warn "credential ${1}: ${2} missing (optional; configure when needed)"
    fi
  }
  _check_credential "ssh key" "/home/openchamber/.ssh/id_ed25519"
  _check_credential "aws config" "${AWS_CONFIG_FILE:-/home/openchamber/.config/aws/config}"
  _check_credential "aws credentials" "${AWS_SHARED_CREDENTIALS_FILE:-/home/openchamber/.config/aws/credentials}"
  _check_credential "gh" "/home/openchamber/.config/gh/hosts.yml"
  _check_credential "tea" "/home/openchamber/.config/tea/config.yml"
  _check_credential "hcloud profile" "/root/.hcloud/config.json"
  _check_credential "tccli" "/home/openchamber/.tccli/default.configure"
  if [ -e "/home/openchamber/.config/opencode/opencode.json" ] || [ -e "/home/openchamber/.config/opencode/opencode.jsonc" ]; then
    ok "credential opencode config: /home/openchamber/.config/opencode/opencode.json{,c} present"
  else
    warn "credential opencode config: /home/openchamber/.config/opencode/opencode.json missing (optional)"
  fi
fi

# ---- Summary --------------------------------------------------------------
printf 'openchamber-doctor: ok=%s warning=%s failure=%s\n' "$OK" "$WARNINGS" "$FAILS"
if [ "$FAILS" -gt 0 ]; then
  printf 'hints: missing tools -> rebuild/pull the image or check PATH; missing persist volume -> add ./data/persist:/home/openchamber/.config/persist and chown 1000:1000 data/persist; broken links -> run openchamber-bootstrap; pending scripts -> run openchamber-provision.\n' >&2
  exit 1
fi
exit 0
