#!/usr/bin/env bash
# fm-inactive-reconcile-lib.sh - the inactive-outcome scan's cadence, shared by
# bin/fm-inactive-reconcile.sh, which owns the scan, and bin/fm-watch.sh, which
# asks before each poll's scan whether that scan has anything to do, so a poll
# with nothing due starts no scan process at all. Source it; it only defines
# functions.

# The scan's clock: FM_INACTIVE_RECONCILE_NOW pins it for tests.
fm_inactive_reconcile_now() {
  case "${FM_INACTIVE_RECONCILE_NOW:-}" in
    ''|*[!0-9]*) date +%s ;;
    *) printf '%s\n' "$FM_INACTIVE_RECONCILE_NOW" ;;
  esac
}

# Seconds since <marker>'s modification time, 999999 when the marker is
# absent, a symlink, or has no readable time, and 0 when it is in the future.
fm_inactive_reconcile_marker_age() {  # <marker>
  local now m
  [ -e "$1" ] && [ ! -L "$1" ] || { printf '999999\n'; return; }
  now=$(fm_inactive_reconcile_now)
  if [ "${_FM_CLASSIFY_UNAME_S:-$(uname)}" = Darwin ]; then
    m=$(/usr/bin/stat -f %m "$1" 2>/dev/null || true)
  else
    m=$(stat -c %Y "$1" 2>/dev/null || true)
  fi
  case "$m" in ''|*[!0-9]*) printf '999999\n'; return ;; esac
  if [ "$now" -lt "$m" ]; then printf '0\n'; else printf '%s\n' $((now - m)); fi
}

# 0 only when an ordinary (not --startup) `fm-inactive-reconcile.sh scan` for
# <home> and <state> would return having done nothing: the home is not a
# secondmate home (so it owes no per-poll ledger delivery and no invalid-marker
# diagnostic), FM_INACTIVE_RECONCILE_SECS and FM_INACTIVE_RECONCILE_BUDGET_SECS
# are valid, the outcome directory is a
# real directory, and the scan marker is younger than that cadence. Every other
# case, including one this cannot establish, is 1: run the scan.
fm_inactive_reconcile_scan_idle() {  # <home> <state>
  local home=$1 state=$2 secs=${FM_INACTIVE_RECONCILE_SECS:-900} age
  [ ! -e "$home/.fm-secondmate-home" ] && [ ! -L "$home/.fm-secondmate-home" ] || return 1
  case "$secs" in ''|*[!0-9]*) return 1 ;; esac
  [ "$secs" -ge 60 ] && [ "$secs" -le 1800 ] || return 1
  # An invalid budget makes the script refuse; let it, so the refusal shows.
  case "${FM_INACTIVE_RECONCILE_BUDGET_SECS:-10}" in ''|*[!0-9]*) return 1 ;; esac
  [ "${FM_INACTIVE_RECONCILE_BUDGET_SECS:-10}" -ge 1 ] && [ "${FM_INACTIVE_RECONCILE_BUDGET_SECS:-10}" -le 30 ] || return 1
  [ -d "$state/terminal-outcomes" ] && [ ! -L "$state/terminal-outcomes" ] || return 1
  age=$(fm_inactive_reconcile_marker_age "$state/.inactive-outcome-reconcile")
  case "$age" in ''|*[!0-9]*) return 1 ;; esac
  [ "$age" -lt "$secs" ]
}
