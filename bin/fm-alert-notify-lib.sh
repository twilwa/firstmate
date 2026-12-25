# shellcheck shell=bash
# fm-alert-notify-lib.sh - the one owner of Firstmate's active-alert notifiers.
# Usage: . bin/fm-alert-notify-lib.sh
#
# An active alert reaches the owner without depending on any agent session,
# pane, or multiplexer status line. Callers: the away-mode wedge alarm
# (bin/fm-supervise-daemon.sh), the silence check (bin/fm-silence-check.sh), and
# the Claude usage-limit stop (bin/fm-claude-stop-autoarm.sh).
# Every channel is best-effort: a missing, failing, or hung channel logs and is
# skipped. fm_alert_notify returns 0 when at least one channel took the alert, 1
# when none did, and 2 when `off` turned the alert off.
#
# Channel directives, one per non-empty, non-comment line of a caller's config:
#   off              disable the active alert entirely, regardless of position
#   auto | default   platform default: macOS -> osascript; otherwise none
#   osascript        macOS Notification Center banner
#   herdr            herdr UI notification (herdr notification show)
#   command:<cmd>    run <cmd> via `sh -c`, summary on $1 and on stdin
# A caller may add channels of its own through fm_alert_emit_extra (the daemon
# adds `rex`); any other directive is logged as unrecognized, redacted.
#
# Caller settings: FM_ALERT_TITLE (the banner title), FM_ALERT_LOG_PREFIX (the
# log-line prefix), and an fm_alert_log function (defaults to stderr).
# Seam: FM_WEDGE_ALARM_EXEC, when set, REPLACES every real notifier: the
# resolved channel name and summary are handed to that command instead. The
# value "discard" fires nothing. The name predates this library and is kept as
# its one test seam. FM_WEDGE_ALARM_TIMEOUT_SECS bounds each notifier (10s).

FM_ALERT_TIMEOUT_SECS_DEFAULT=10
FM_ALERT_NOTIFIER_PID=
: "${FM_ALERT_TITLE:=firstmate alert}"
: "${FM_ALERT_LOG_PREFIX:=alert}"
declare -F fm_alert_log >/dev/null 2>&1 || fm_alert_log() { printf '%s\n' "$*" >&2; }

# Print each directive of <config-file>, trimmed, one per line; print nothing
# when the file is absent or holds none.
fm_alert_channels() {  # <config-file>
  local line
  [ -f "$1" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [ -n "$line" ] || continue
    case "$line" in '#'*) continue ;; esac
    printf '%s\n' "$line"
  done < "$1"
}

# Print the channel directives of a config/silence-alert file, one per line:
# every directive except its label= line.
fm_alert_home_channels() {  # <config-file>
  fm_alert_channels "$1" | grep -v '^label=' || true
}

# Print the words that name <home> in an alert: the label= line of its
# config/silence-alert file, else the home directory's name.
fm_alert_home_label() {  # <config-file> <home>
  local label
  label=$(sed -n 's/^label=//p' "$1" 2>/dev/null | head -n 1)
  [ -n "$label" ] || { label=${2%/}; label=${label##*/}; }
  printf '%s\n' "$label"
}

# The platform's default OS-level channel for `auto`: macOS reaches the owner
# through an osascript banner; other platforms have no built-in channel, so
# this prints nothing.
fm_alert_platform_default() {
  case "$(uname)" in
    Darwin) command -v osascript >/dev/null 2>&1 && printf 'osascript' ;;
    *) : ;;
  esac
}

fm_alert_run_bounded() {  # <channel> <command...>
  local channel=$1 timeout monitor_was_on=0 pid start elapsed rc
  shift
  timeout=${FM_WEDGE_ALARM_TIMEOUT_SECS:-$FM_ALERT_TIMEOUT_SECS_DEFAULT}
  case "$timeout" in
    ''|*[!0-9]*) timeout=$FM_ALERT_TIMEOUT_SECS_DEFAULT ;;
    *) [ "$timeout" -gt 0 ] 2>/dev/null || timeout=$FM_ALERT_TIMEOUT_SECS_DEFAULT ;;
  esac
  case $- in *m*) monitor_was_on=1 ;; esac
  set -m 2>/dev/null || true
  case $- in
    *m*) ;;
    *) fm_alert_log "$FM_ALERT_LOG_PREFIX: ${channel} notifier skipped because its watchdog could not start"; return 125 ;;
  esac
  "$@" &
  pid=$!
  FM_ALERT_NOTIFIER_PID=$pid
  start=$SECONDS
  while kill -0 "-$pid" 2>/dev/null; do
    elapsed=$((SECONDS - start))
    if [ "$elapsed" -ge "$timeout" ]; then
      fm_alert_stop_active_notifier
      [ "$monitor_was_on" -eq 1 ] || set +m 2>/dev/null || true
      fm_alert_log "$FM_ALERT_LOG_PREFIX: ${channel} notifier timed out after ${elapsed}s (limit ${timeout}s)"
      return 124
    fi
    sleep 0.1
  done
  if wait "$pid"; then rc=0; else rc=$?; fi
  FM_ALERT_NOTIFIER_PID=
  [ "$monitor_was_on" -eq 1 ] || set +m 2>/dev/null || true
  return "$rc"
}

fm_alert_stop_active_notifier() {
  local pid=${FM_ALERT_NOTIFIER_PID:-}
  [ -n "$pid" ] || return 0
  FM_ALERT_NOTIFIER_PID=
  kill -TERM "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
  sleep 0.2
  kill -KILL "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
}

# The seam: return 0 or 1 when the override handled the channel, 2 when none.
fm_alert_override() {  # <channel> <summary>
  local channel=$1 summary=$2 rc exec_override=${FM_WEDGE_ALARM_EXEC:-}
  case "$exec_override" in
    '') return 2 ;;
    discard) return 0 ;;
    *)
      fm_alert_run_bounded "$channel" "$exec_override" "$channel" "$summary" >/dev/null 2>&1
      rc=$?
      [ "$rc" -eq 0 ] && return 0
      fm_alert_log "$FM_ALERT_LOG_PREFIX: notifier override exited $rc for channel '$channel'"
      return 1 ;;
  esac
}

# A macOS Notification Center banner. The summary is passed as an argv item,
# never interpolated into the AppleScript source.
fm_alert_via_osascript() {  # <summary>
  local summary=$1 rc
  fm_alert_override osascript "$summary"
  rc=$?
  case "$rc" in
    0) return 0 ;;
    1) return 1 ;;
  esac
  command -v osascript >/dev/null 2>&1 || {
    fm_alert_log "$FM_ALERT_LOG_PREFIX: osascript not found; cannot post a macOS notification"; return 1; }
  fm_alert_run_bounded osascript osascript -e 'on run argv' \
    -e 'display notification (item 1 of argv) with title (item 2 of argv) sound name "Basso"' \
    -e 'end run' "$summary" "$FM_ALERT_TITLE" >/dev/null 2>&1 && return 0
  fm_alert_log "$FM_ALERT_LOG_PREFIX: osascript notification failed"
  return 1
}

# A herdr UI notification, separate from any pane and its status line.
fm_alert_via_herdr() {  # <summary>
  local summary=$1 rc
  fm_alert_override herdr "$summary"
  rc=$?
  case "$rc" in
    0) return 0 ;;
    1) return 1 ;;
  esac
  command -v herdr >/dev/null 2>&1 || {
    fm_alert_log "$FM_ALERT_LOG_PREFIX: herdr not found; cannot post a herdr notification"; return 1; }
  fm_alert_run_bounded herdr herdr notification show "$FM_ALERT_TITLE" \
    --body "$summary" --sound request >/dev/null 2>&1 && return 0
  fm_alert_log "$FM_ALERT_LOG_PREFIX: herdr notification failed"
  return 1
}

# An owner-supplied command, with the summary on $1 and on stdin, so an alert
# can reach a phone or pager. The configured command is never logged.
fm_alert_via_command() {  # <cmd> <summary>
  local cmd=$1 summary=$2 rc
  fm_alert_override command "$summary"
  rc=$?
  case "$rc" in
    0) return 0 ;;
    1) return 1 ;;
  esac
  [ -n "$cmd" ] || { fm_alert_log "$FM_ALERT_LOG_PREFIX: empty command: channel; nothing to run"; return 1; }
  fm_alert_run_bounded command sh -c "$cmd" fm-alert "$summary" \
    <<< "$summary" >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 0 ] && return 0
  fm_alert_log "$FM_ALERT_LOG_PREFIX: command channel exited $rc (command redacted)"
  return 1
}

# Fire one resolved channel. A channel this library does not own goes to the
# caller's fm_alert_emit_extra <channel> <summary> when one is defined.
fm_alert_emit() {  # <channel> <summary> [cmd]
  case "$1" in
    osascript) fm_alert_via_osascript "$2" ;;
    herdr) fm_alert_via_herdr "$2" ;;
    command) fm_alert_via_command "${3:-}" "$2" ;;
    *)
      if declare -F fm_alert_emit_extra >/dev/null 2>&1; then
        fm_alert_emit_extra "$1" "$2"
      else
        fm_alert_log "$FM_ALERT_LOG_PREFIX: unrecognized active-alert channel directive (redacted)${FM_ALERT_UNRECOGNIZED_NOTE:-}"
        return 1
      fi ;;
  esac
}

# Fire every directive on stdin, best-effort (header: return codes). Any `off`
# disables the alert regardless of position. FM_ALERT_EXTRA_CHANNELS names the
# space-separated extra channel names the caller's fm_alert_emit_extra owns.
fm_alert_notify() {  # <summary>; directives on stdin
  local summary=$1 ch sent=1
  local -a channels=()
  while IFS= read -r ch; do
    [ -n "$ch" ] || continue
    channels+=("$ch")
  done
  for ch in ${channels[@]+"${channels[@]}"}; do
    [ "$ch" = off ] && return 2
  done
  for ch in ${channels[@]+"${channels[@]}"}; do
    case "$ch" in auto|default) ch=$(fm_alert_platform_default) ;; esac
    case "$ch" in
      '') fm_alert_log "$FM_ALERT_LOG_PREFIX: no OS-level alert channel on $(uname)${FM_ALERT_NO_CHANNEL_NOTE:-}" ;;
      osascript|herdr) ! fm_alert_emit "$ch" "$summary" || sent=0 ;;
      command:*) ! fm_alert_emit command "$summary" "${ch#command:}" || sent=0 ;;
      *)
        case " ${FM_ALERT_EXTRA_CHANNELS:-} " in
          *" $ch "*) ! fm_alert_emit "$ch" "$summary" || sent=0 ;;
          *) fm_alert_log "$FM_ALERT_LOG_PREFIX: unrecognized active-alert channel directive (redacted)${FM_ALERT_UNRECOGNIZED_NOTE:-}" ;;
        esac ;;
    esac
  done
  return "$sent"
}
