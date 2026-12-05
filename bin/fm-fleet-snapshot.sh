#!/usr/bin/env bash
# fm-fleet-snapshot.sh - structured fleet snapshot with observational caching.
#
# Output contract: `--json` prints one object with schema
# `fm-fleet-snapshot.v1`.
# The command does not acquire the session lock, drain wakes, arm watchers,
# mutate backlog state, or write reports. Its default ledger collector may
# atomically refresh parent-side cached copies of remote home summaries under
# state/secondmate-summary-cache, and every task observation may atomically
# refresh the per-task row cache below, and every output mode may atomically
# publish the shared result below; those observational cache writes are its
# only fleet-state mutations.
#
# Shared result (producer-owned internal record; never hand-edit it):
# state/fleet-snapshot-shared holds one <mode>.result per output mode (json,
# secondmate-home-summary, contribution-input), so concurrent and back-to-back
# callers share one computation. Staleness bound: a result is served only when
# its computation began less than FM_SNAPSHOT_SHARED_MAX_AGE seconds (default
# 15, and never more than 15) before the caller asked, so a served document's
# `generated` time is at most 15 seconds older than the request. It is also
# served only while its key still matches exactly, so only callers with
# identical FM_* settings and an identical binary, socket, and backend
# environment share a result. The key is the mode, every FM_* setting, PATH,
# HOME, TMUX, TMUX_TMPDIR, HERDR_ENV, HERDR_SESSION, HERDR_SOCKET_PATH,
# HERDR_PANE_ID, HC_SESSION, HC_TERMINAL_ID, HC_TERMINAL_SOCKET,
# CMUX_WORKSPACE_ID, TERM_PROGRAM, REX_BLOCK, REX_SESSION, REX_BIN_DIR,
# PASEO_AGENT_ID, PASEO_WORKSPACE_ID, CODEX_HOME, XDG_RUNTIME_DIR, and
# XDG_STATE_HOME, and the identity (device, inode, size, modification and change
# time) of the code - this script and every bin/*.sh, bin/*.jq, and
# bin/backends/*.sh, which covers every library and helper it sources or runs -
# and of these records the computation reads: data/backlog.md,
# data/secondmates.md, data/<id>/contributions.json,
# config/contribution-review-bots, state/.afk-contract,
# state/decision-bindings/*, and every state/<id>.meta, .status, .turn-ended,
# .review-park, .pr-poll-merge-notified, .pr-poll-retirement, .merge-authority,
# .busy-state, .busy-state.lock, .busy-gen, .model-stream, .model-stream-order,
# .model-progress, .cursor-session, and .muse-session, read before the
# computation starts. Any change to those files, or a task added or removed,
# therefore invalidates it before the next read; every other input (live
# endpoints, reports, worktrees, remote and child homes) is covered by the
# staleness bound alone. The
# directory and its files are private (0700 and 0600), and a directory that is
# not this user's or grants group or other access, or a result file that is not
# this user's, is never read or used. A record is one fixed-width header line
# (format tag, computation start epoch, total file size, SHA-256 of the
# document), one key line holding the key's SHA-256 digest (no setting's value
# is stored), then the document exactly as the computation printed it; it is
# written under a temporary name and renamed, so a reader never sees a partial
# record, and it is read once and served only when its size and document digest
# match. A missing, damaged, resized, altered, version-mismatched, mismatched,
# or expired record, an input without sub-second times, no perl, sha256sum, or
# shasum, or an unusable directory makes the call compute live exactly as
# before. One caller at a time computes: it holds a kernel flock on
# <mode>.lock, so the lock is exclusive and released when its holder exits or
# dies, and only the holder computes, publishes, and writes or removes
# <mode>.computing ("<pid> <process-start> <start-epoch> <key-digest>"). Others
# wait at most FM_SNAPSHOT_SHARED_WAIT seconds (default 90), re-reading their
# key on every poll and stopping as soon as it differs from the computation's or
# that computation began too long before their request to serve it; a record
# whose pid is gone, or now has another process start time, is a dead caller's
# leftover and is ignored. A caller that stops waiting, or whose computation
# fails, computes live itself. Temporary records carry their writer's pid and
# process start time, and are removed once that writer is gone. Only a
# successful computation's stdout is shared: exit status 0 and the same
# document, with no stderr, for a served caller.
# FM_SNAPSHOT_SHARED_MAX_AGE=0 turns sharing off.
#
# Every backend read in this process tree is non-starting
# (FM_BACKEND_HERDR_NO_START=1), so a snapshot never starts or waits on a Herdr
# server.
#
# Per-task row cache (producer-owned internal record; never hand-edit it):
# state/fleet-snapshot-task-cache holds one <id>.entry per task. An entry stores
# only the row parts derived from the task's metadata and status files: the last
# status event (raw, verb, note, emission epoch), the status-derived PR URL, and
# the open-decision fold before lifecycle reconciliation. It is keyed on the
# identity (device, inode, size, modification and change time) of both input
# files, plus the identity of this script and bin/fm-classify-lib.sh, the
# classifier's fold version, and the resolve verb, captain-held verb, and
# reserved key prefix overrides; any key difference recomputes the entry. An
# input whose modification or change time has no nonzero sub-second part (a
# coarse-timestamp filesystem, or a time restored to a whole second) is never
# keyed, so that task is computed fresh. The code identity is taken once before
# any library is sourced; when it lacks those sub-second times, or the code's
# identity at key time or at write time differs from it, the run neither reads
# nor writes the cache. The input identities are read before the files are
# captured and read again after the status file is captured; a hit
# requires them to be unchanged across the capture, and a task whose inputs
# changed meanwhile is computed from its captured copies and not written. Live
# inputs are never cached and are read on every run: current state
# (fm-crew-state.sh), endpoint presence and agent liveness, worktree, home, and
# report presence, the observation time and every age, and the reconciliation
# that clears open decisions from current state. Entries are written to a
# temporary file and renamed, so readers never see a partial record; an entry
# whose header, key, field order, or end marker does not match exactly, or
# whose cached open decisions are not the fold's compact array of
# {key,verb,summary} string objects, is discarded and rebuilt, and an entry
# whose task left the inventory is pruned.
# A degraded observation (a generation change or a failed read) is never
# written. An unwritable directory or an unreadable identity leaves the run
# uncached, never wrong. Cached and uncached runs print the same document.
#
# Top-level fields:
#   schema: stable schema id.
#   generated: UTC observation time at which the computation of this document
#     began; a shared result's is at most 15 seconds before the request.
#   fm_home: resolved operational home.
#   roots: resolved root/config/data/state/projects directories.
#   backlog: {path,present,records[]} where records are ordered as written in
#     data/backlog.md and cover In flight, Queued, and Done.
#     Canonical tasks-axi rows are structured; free-form non-empty lines in
#     those sections are preserved as unstructured records.
#     Structured rows preserve captain-hold metadata such as hold_kind,
#     hold_reason, and hold_until when tasks-axi emits it. They also carry
#     normalized current_role, requires_child_metadata, blocked_by_ids,
#     unresolved_blocker_ids, captain_actionable, hold_set, hold_age_days,
#     and hold_bucket fields.
#     Repeated blocker tokens remain ordered; a blocker resolves only when its
#     structured record is Done, and missing ids stay open.
#     There is no separate decision type: any captain-held task is the same
#     primitive, whatever kind its row carries.
#     hold_bucket is the single classification for every captain hold, decided
#     only from structured fields - state, hold_kind, hold_until,
#     unresolved_blocker_ids, and the machine-written hold-set timestamp. No
#     hold reason or body prose is ever matched. The buckets are total and
#     mutually exclusive, so every captain hold lands in exactly one and none
#     can fall through: "blocked" when any blocker is unresolved, else "dated"
#     when hold_until is still in the future, else "aged" when an undated hold
#     is at least FM_SNAPSHOT_UNDATED_HOLD_AGE_DAYS old (default 14; legacy
#     unstamped holds fall back to `since`), else "live". A non-captain or Done
#     row carries null.
#     captain_actionable means "waiting on the captain now" and is exactly
#     hold_bucket == "live".
#     hold_age_days is the hold's age when computable, else null.
#     Aging is a projection safety net only: the durable deferral is the
#     recorded `answer --defer-until` (the keyed intake's `defer` mode).
#     Renderers keep every non-live bucket out of the default Captain's Call,
#     project it as a Charted Next gate stating why, and disclose it in
#     omitted[]; --all-decisions reveals every captain hold available within the
#     bounded snapshot.
#   tasks[]: one row per task metadata record captured at snapshot start, sorted
#     by id. A record removed before capture is omitted. If a captured task's
#     generation changes while observations run, its selected metadata remains
#     but mutable current-state, status, report, and endpoint evidence is discarded
#     rather than attributed to the replacement generation.
#     model and effort are the captured metadata values, or null when absent.
#     Local current_state is parsed from bin/fm-crew-state.sh <id> and preserves
#     state, source, detail, and raw line separately. Remote secondmate rows use
#     an explicit unknown value because their endpoint liveness belongs to
#     supervision rather than this snapshot path.
#     paths.status_log.last_event is historical wake-event data only, never
#     current state. age_seconds is null when the emission time is unknown;
#     fm-classify-lib.sh owns the optional emission-time field, and only the
#     age derived from it is published here. A future event time leaves that age
#     unknown rather than clamped to zero.
#     hints.open_decisions is the keyed open-decision set returned by
#     fm-classify-lib.sh's authoritative status_open_decisions fold and reconciled
#     against current_state; hints.pending_decision and hints.blocked_event are
#     booleans derived from that set.
#     endpoint.exists is the cheap local backend endpoint-presence read.
#     endpoint.agent_alive is populated for local secondmates only, where it is
#     useful return-channel supervision data; remote secondmates use "unknown"
#     without a probe, and other tasks use "not_checked".
#   scout_reports[]: present data/<id>/report.md pointers.
#   main_inventory: {valid,reason,orphan_in_flight[],unstructured_current_count} -
#     main-home current-inventory checks shared with secondmate_home_summary_json
#     (orphan structured in-flight ids with no state/<id>.meta, and unstructured
#     current backlog rows). Does not invent live tasks; meta remains truth for
#     workers. Bearings maps failures into omitted[] disclosure (and a Charted
#     Next gate line) rather than silent empty Underway.
#   secondmate_current: {records[],total,shown,truncated} - bounded current summaries
#     for registered secondmates, selected from validated structured state inside
#     each home with explicit provenance, freshness, endpoint evidence, and unknown
#     failure reasons. Parent status and bounded terminal evidence are historical,
#     untrusted supplements only and never override readable structured-home facts.
#     parent_event carries age_seconds from the task's paths.status_log.last_event
#     above. An unreadable-home fallback reports freshness.age_seconds from the
#     observed status file's mtime instead: freshness is how fresh this snapshot's
#     own observation is, never when a worker emitted the event.
#     Each structured-home record carries active_children, decisions_open, holds,
#     queued, landed, endpoints, counts, and omitted; active_children entries
#     carry the child task's model and effort, null when absent.
#     provenance.summary_source
#     distinguishes "local-ledger", "remote-ledger", and "remote-ledger-cache";
#     freshness is "cached" only for the cache source, and observed_at/age_seconds
#     come from the selected summary's generation. Every successfully sampled home also carries
#     reconcile_inventory independently of projection trust.
#     Actionable captain holds appear in decisions_open; every captain hold remains
#     in the bounded queued inventory with its structured classification metadata.
#     Generated captain-hold rows in decisions_open and queued carry the full
#     question for presentation; their overview summary, reason, title, and
#     hold_reason fields stay bounded.
#     Before that queued bound is applied, non-captain-actionable rows are selected
#     ahead of captain-actionable rows so separately projected live decisions cannot
#     crowd Charted-Next-eligible work out of the summary. Each group is ordered by
#     filed date newest first, with undated rows stable at the end.
#     A queued title, blocked_reason, or hold_reason crosses untruncated (whitespace
#     collapsed only), so the lavish board's Charted Next text survives the handoff
#     whole; the summary byte cap alone bounds those fields.
#     Structured-home input must declare the current home-summary and hold-classifier
#     schemas; a live ledger or cached copy missing either declaration or declaring
#     an unsupported version is unavailable even when it contains no captain holds.
#     These schemas also accept v1 summaries from older producers.
#   secondmate_landed: {records[],truncated[],unreadable[],partial[]} - the
#     compatibility landed-work roll-up derived from secondmate_current. Readable
#     structured homes are partial, not unreadable, when an unavailable child state
#     or a backlog-vs-metadata inventory mismatch makes their summary incomplete;
#     they retain independently trustworthy structured surfaces. An inventory
#     mismatch also keeps the home's own current classification, which only an
#     unavailable child state or an untrustworthy backlog collapses to unknown.
#     Which closed rows a home contributes is bin/fm-landed-lib.sh's rule, shared
#     with the bearings projection so one Recently Landed section has one owner.
#   contributions: cached owned-contribution coverage; fm-contributions.sh owns it.
#   secondmate_guidance: return-channel action note for renderers and bearings.
#
# --contribution-input prints only the canonical backlog/tasks ownership pair,
# without worker observations or cross-home collection, for the home-local poll.
# Compatibility: JSON is the primary machine-readable surface.
# Human views must render this output instead of parsing state files again.
set -u

JSON_TRANSPORT_DIR=
cleanup_json_files() {
  [ -n "$JSON_TRANSPORT_DIR" ] || return 0
  rm -rf -- "$JSON_TRANSPORT_DIR"
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
PROJECTS="${FM_PROJECTS_OVERRIDE:-$FM_HOME/projects}"
BACKLOG="$DATA/backlog.md"

# Cross-home bounds are explicit so one broken or unexpectedly large home cannot
# hang or explode the parent snapshot.
FM_SNAPSHOT_SECONDMATES=${FM_SNAPSHOT_SECONDMATES:-20}
FM_SNAPSHOT_CREW_STATE_TIMEOUT=${FM_SNAPSHOT_CREW_STATE_TIMEOUT:-10}
FM_SNAPSHOT_LOCAL_READ_CONCURRENCY=${FM_SNAPSHOT_LOCAL_READ_CONCURRENCY:-8}
FM_SNAPSHOT_BUDGET=${FM_SNAPSHOT_BUDGET:-5}
FM_SNAPSHOT_CACHE_DIR=${FM_SNAPSHOT_CACHE_DIR:-$STATE/secondmate-summary-cache}
FM_SNAPSHOT_SECONDMATE_MAX_BYTES=${FM_SNAPSHOT_SECONDMATE_MAX_BYTES:-262144}
FM_SNAPSHOT_SECONDMATE_CHILDREN=${FM_SNAPSHOT_SECONDMATE_CHILDREN:-20}
FM_SNAPSHOT_SECONDMATE_QUEUED=${FM_SNAPSHOT_SECONDMATE_QUEUED:-20}
FM_SNAPSHOT_SECONDMATE_DECISIONS=${FM_SNAPSHOT_SECONDMATE_DECISIONS:-20}
FM_SNAPSHOT_TERMINAL_LINES=${FM_SNAPSHOT_TERMINAL_LINES:-8}
FM_SNAPSHOT_TERMINAL_BYTES=${FM_SNAPSHOT_TERMINAL_BYTES:-4096}
FM_SNAPSHOT_TERMINAL_TIMEOUT=${FM_SNAPSHOT_TERMINAL_TIMEOUT:-2}
FM_SNAPSHOT_PARENT_ACTIVITY_LINES=${FM_SNAPSHOT_PARENT_ACTIVITY_LINES:-256}
FM_SNAPSHOT_PARENT_ACTIVITY_BYTES=${FM_SNAPSHOT_PARENT_ACTIVITY_BYTES:-65536}
FM_SNAPSHOT_PARENT_ACTIVITIES=${FM_SNAPSHOT_PARENT_ACTIVITIES:-20}
FM_SNAPSHOT_PARENT_ACTIVITY_TIMEOUT=${FM_SNAPSHOT_PARENT_ACTIVITY_TIMEOUT:-2}
FM_SNAPSHOT_REGISTRY_LINES=${FM_SNAPSHOT_REGISTRY_LINES:-256}
FM_SNAPSHOT_REGISTRY_BYTES=${FM_SNAPSHOT_REGISTRY_BYTES:-65536}
FM_SNAPSHOT_REGISTRY_RECORDS=${FM_SNAPSHOT_REGISTRY_RECORDS:-40}
FM_SNAPSHOT_REGISTRY_TIMEOUT=${FM_SNAPSHOT_REGISTRY_TIMEOUT:-2}
validate_positive_bound() {  # <name> <value>
  case "$2" in
    ''|*[!0-9]*|0)
      printf 'fm-fleet-snapshot: %s must be a positive integer\n' "$1" >&2
      exit 2
      ;;
  esac
}
case "$FM_SNAPSHOT_SECONDMATES" in
  ''|*[!0-9]*)
    echo "fm-fleet-snapshot: FM_SNAPSHOT_SECONDMATES must be a non-negative integer" >&2
    exit 2
    ;;
esac
validate_positive_bound FM_SNAPSHOT_CREW_STATE_TIMEOUT "$FM_SNAPSHOT_CREW_STATE_TIMEOUT"
validate_positive_bound FM_SNAPSHOT_LOCAL_READ_CONCURRENCY "$FM_SNAPSHOT_LOCAL_READ_CONCURRENCY"
validate_positive_bound FM_SNAPSHOT_BUDGET "$FM_SNAPSHOT_BUDGET"
validate_positive_bound FM_SNAPSHOT_SECONDMATE_MAX_BYTES "$FM_SNAPSHOT_SECONDMATE_MAX_BYTES"
validate_positive_bound FM_SNAPSHOT_SECONDMATE_CHILDREN "$FM_SNAPSHOT_SECONDMATE_CHILDREN"
validate_positive_bound FM_SNAPSHOT_SECONDMATE_QUEUED "$FM_SNAPSHOT_SECONDMATE_QUEUED"
validate_positive_bound FM_SNAPSHOT_SECONDMATE_DECISIONS "$FM_SNAPSHOT_SECONDMATE_DECISIONS"
validate_positive_bound FM_SNAPSHOT_TERMINAL_LINES "$FM_SNAPSHOT_TERMINAL_LINES"
validate_positive_bound FM_SNAPSHOT_TERMINAL_BYTES "$FM_SNAPSHOT_TERMINAL_BYTES"
validate_positive_bound FM_SNAPSHOT_TERMINAL_TIMEOUT "$FM_SNAPSHOT_TERMINAL_TIMEOUT"
validate_positive_bound FM_SNAPSHOT_PARENT_ACTIVITY_LINES "$FM_SNAPSHOT_PARENT_ACTIVITY_LINES"
validate_positive_bound FM_SNAPSHOT_PARENT_ACTIVITY_BYTES "$FM_SNAPSHOT_PARENT_ACTIVITY_BYTES"
validate_positive_bound FM_SNAPSHOT_PARENT_ACTIVITIES "$FM_SNAPSHOT_PARENT_ACTIVITIES"
validate_positive_bound FM_SNAPSHOT_PARENT_ACTIVITY_TIMEOUT "$FM_SNAPSHOT_PARENT_ACTIVITY_TIMEOUT"
validate_positive_bound FM_SNAPSHOT_REGISTRY_LINES "$FM_SNAPSHOT_REGISTRY_LINES"
validate_positive_bound FM_SNAPSHOT_REGISTRY_BYTES "$FM_SNAPSHOT_REGISTRY_BYTES"
validate_positive_bound FM_SNAPSHOT_REGISTRY_RECORDS "$FM_SNAPSHOT_REGISTRY_RECORDS"
validate_positive_bound FM_SNAPSHOT_REGISTRY_TIMEOUT "$FM_SNAPSHOT_REGISTRY_TIMEOUT"
FM_SNAPSHOT_UNDATED_HOLD_AGE_DAYS=${FM_SNAPSHOT_UNDATED_HOLD_AGE_DAYS:-14}
case "$FM_SNAPSHOT_UNDATED_HOLD_AGE_DAYS" in
  ''|*[!0-9]*)
    echo "fm-fleet-snapshot: FM_SNAPSHOT_UNDATED_HOLD_AGE_DAYS must be a non-negative integer" >&2
    exit 2
    ;;
esac

# Print "<dev>|<inode>|<size>|<mtime>|<ctime>|<path>" for each named file that
# stat can read, following symlinks as the capture copy does, in argument order.
# One process for the whole inventory; missing files print nothing. GNU prints
# local time, so UTC keeps one file's identity the same for every caller's TZ.
snapshot_identity_lines() {  # <file>...
  if [ "${OSTYPE#darwin}" != "$OSTYPE" ]; then
    LC_ALL=C /usr/bin/stat -L -f '%d|%i|%z|%Fm|%Fc|%N' -- "$@" 2>/dev/null
  else
    LC_ALL=C TZ=UTC0 stat -L -c '%d|%i|%s|%y|%z|%n' -- "$@" 2>/dev/null
  fi
  return 0
}

# Split one snapshot_identity_lines line into snapshot_ident_path and
# snapshot_ident; a line without all five identity fields fails.
snapshot_identity_parse() {  # <line>
  local rest=$1
  [ -n "$rest" ] || return 1
  rest=${rest#*|}; rest=${rest#*|}; rest=${rest#*|}; rest=${rest#*|}; rest=${rest#*|}
  snapshot_ident_path=$rest
  snapshot_ident=${1%"|$rest"}
  case "$snapshot_ident" in *'|'*'|'*'|'*'|'*) return 0 ;; esac
  return 1
}

# Succeed when an identity's modification and change times both carry a
# nonzero sub-second part. A whole-second time cannot tell a rewrite within the
# same second apart, so such an input is never keyed.
snapshot_ident_subsecond() {  # <ident>
  local rest=$1 t frac
  rest=${rest#*|}; rest=${rest#*|}; rest=${rest#*|}
  for t in "${rest%%|*}" "${rest#*|}"; do
    case "$t" in *.*) ;; *) return 1 ;; esac
    frac=${t#*.}
    frac=${frac%% *}
    case "$frac" in *[1-9]*) ;; *) return 1 ;; esac
  done
  return 0
}

# --- shared result (contract in the header) -----------------------------------
FM_SNAPSHOT_SHARED_MAX_AGE=${FM_SNAPSHOT_SHARED_MAX_AGE:-15}
FM_SNAPSHOT_SHARED_WAIT=${FM_SNAPSHOT_SHARED_WAIT:-90}
case "$FM_SNAPSHOT_SHARED_MAX_AGE" in
  ''|*[!0-9]*)
    echo "fm-fleet-snapshot: FM_SNAPSHOT_SHARED_MAX_AGE must be a non-negative integer" >&2
    exit 2
    ;;
esac
validate_positive_bound FM_SNAPSHOT_SHARED_WAIT "$FM_SNAPSHOT_SHARED_WAIT"
# 15 seconds is the ceiling, not only the default.
[ "$FM_SNAPSHOT_SHARED_MAX_AGE" -le 15 ] || FM_SNAPSHOT_SHARED_MAX_AGE=15
SNAPSHOT_SHARED_HEADER=fm-fleet-snapshot-shared.v2
SNAPSHOT_SHARED_DIR=$STATE/fleet-snapshot-shared
SNAPSHOT_SHARED_TMP=
SNAPSHOT_SHARED_INFO=
SNAPSHOT_SHARED_LOCKED=0
SNAPSHOT_SHARED_RAN=0
# Every FM_* setting can change the document, and so can the environment that
# picks the binaries, sockets, and backends the computation reads, so each is
# part of the key. They are read once here, before any library this run sources
# adds its own; an unset name is told apart from an empty one.
SNAPSHOT_SHARED_ENV=
for _snapshot_shared_name in ${!FM_@} PATH HOME TMUX TMUX_TMPDIR HERDR_ENV \
  HERDR_SESSION HERDR_SOCKET_PATH HERDR_PANE_ID HC_SESSION HC_TERMINAL_ID \
  HC_TERMINAL_SOCKET CMUX_WORKSPACE_ID TERM_PROGRAM REX_BLOCK REX_SESSION \
  REX_BIN_DIR PASEO_AGENT_ID PASEO_WORKSPACE_ID CODEX_HOME XDG_RUNTIME_DIR \
  XDG_STATE_HOME; do
  [ "$_snapshot_shared_name" != FM_SNAPSHOT_SHARED_INNER ] || continue
  if [ -n "${!_snapshot_shared_name+set}" ]; then
    printf -v _snapshot_shared_value '=%q' "${!_snapshot_shared_name}"
  else
    _snapshot_shared_value=' unset'
  fi
  SNAPSHOT_SHARED_ENV="$SNAPSHOT_SHARED_ENV $_snapshot_shared_name$_snapshot_shared_value"
done
unset _snapshot_shared_name _snapshot_shared_value

# printf's %(...)T is a bash 4.2 builtin; stock macOS Bash 3.2 still forks date.
if [ "${BASH_VERSINFO[0]}" -gt 4 ] || { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -ge 2 ]; }; then
  snapshot_shared_now() { printf -v "$1" '%(%s)T' -1; }
else
  snapshot_shared_now() { printf -v "$1" '%s' "$(date +%s)"; }
fi

# Set <var> to the SHA-256 hex digest of stdin; fails without a SHA-256 tool.
snapshot_shared_sha256_to() {  # <var>
  local _snapshot_sha
  if command -v sha256sum >/dev/null 2>&1; then
    _snapshot_sha=$(sha256sum 2>/dev/null) || return 1
  elif command -v shasum >/dev/null 2>&1; then
    _snapshot_sha=$(shasum -a 256 2>/dev/null) || return 1
  else
    return 1
  fi
  _snapshot_sha=${_snapshot_sha%% *}
  case "$_snapshot_sha" in *[!0-9a-f]*) return 1 ;; esac
  [ "${#_snapshot_sha}" -eq 64 ] || return 1
  printf -v "$1" '%s' "$_snapshot_sha"
}

# Succeed when the shared directory exists, is no symlink, belongs to this user,
# and grants no group or other access; anything else is never read or used.
snapshot_shared_dir_private() {
  local mode
  [ -d "$SNAPSHOT_SHARED_DIR" ] && [ ! -L "$SNAPSHOT_SHARED_DIR" ] && [ -O "$SNAPSHOT_SHARED_DIR" ] || return 1
  if [ "${OSTYPE#darwin}" != "$OSTYPE" ]; then
    mode=$(/usr/bin/stat -f '%Lp' -- "$SNAPSHOT_SHARED_DIR" 2>/dev/null) || return 1
  else
    mode=$(stat -c '%a' -- "$SNAPSHOT_SHARED_DIR" 2>/dev/null) || return 1
  fi
  [ "$mode" = 700 ]
}

# Set snapshot_shared_key to the SHA-256 digest of the invalidation key for
# <mode> and snapshot_shared_size to the size of that mode's published result
# (empty when absent). Fails, leaving sharing off for this run, when any tracked
# input's identity is unreadable, lacks sub-second times, or cannot be put on one
# line, or when no SHA-256 tool is available.
snapshot_shared_key_read() {  # <mode>
  local mode=$1 entry="$SNAPSHOT_SHARED_DIR/$1.result" ids='' path line identities
  local -a files=()
  snapshot_shared_key='' snapshot_shared_size=''
  # The code: this script and every Firstmate library, adapter, and helper it
  # sources or runs. Then every record the computation reads, its own,
  # fm-crew-state.sh's, and contribution assembly's.
  for path in "$SCRIPT_DIR"/*.sh "$SCRIPT_DIR"/*.jq "$SCRIPT_DIR"/backends/*.sh \
    "$BACKLOG" "$DATA"/secondmates.md "$DATA"/*/contributions.json "$CONFIG"/contribution-review-bots \
    "$STATE"/.afk-contract "$STATE"/*.meta "$STATE"/*.status \
    "$STATE"/*.turn-ended "$STATE"/*.review-park "$STATE"/*.pr-poll-merge-notified \
    "$STATE"/*.pr-poll-retirement "$STATE"/*.merge-authority "$STATE"/*.busy-state \
    "$STATE"/*.busy-state.lock "$STATE"/*.busy-gen "$STATE"/*.model-stream \
    "$STATE"/*.model-stream-order "$STATE"/*.model-progress "$STATE"/*.cursor-session \
    "$STATE"/*.muse-session "$STATE"/decision-bindings/*; do
    [ -e "$path" ] || [ -L "$path" ] || continue
    files[${#files[@]}]=$path
  done
  files[${#files[@]}]=$entry
  identities=$(snapshot_identity_lines "${files[@]}")
  # One pass checks every identity line (all five fields, and modification and
  # change times with a nonzero sub-second part), takes the published result's
  # size out of the key, and keeps the rest in argument order. Its first line
  # is "ok <result-size>" only when every line passed.
  ids=$(printf '%s\n' "$identities" | LC_ALL=C awk -F'|' -v entry="$entry" '
    function subsecond(t, f) {
      if (index(t, ".") == 0) return 0
      f = substr(t, index(t, ".") + 1); sub(/ .*/, "", f)
      return f ~ /[1-9]/
    }
    NF == 0 { next }
    {
      if (NF < 6) { bad = 1; exit }
      path = $6; for (i = 7; i <= NF; i++) path = path "|" $i
      if (path == entry) { size = $3; next }
      if (!subsecond($4) || !subsecond($5) || $0 ~ /\t/) { bad = 1; exit }
      lines = lines "\t" $0
      if (path == script) seen = 1
    }
    END { if (bad || !seen) exit 1; printf "ok %s\n%s", size, lines }
  ' script="$SCRIPT_DIR/fm-fleet-snapshot.sh") || return 1
  case "$ids" in ok\ *) ;; *) return 1 ;; esac
  line=${ids%%$'\n'*}
  snapshot_shared_size=${line#ok }
  case "$snapshot_shared_size" in *[!0-9]*) return 1 ;; esac
  ids=${ids#*$'\n'}
  snapshot_shared_sha256_to snapshot_shared_key < <(printf '%s' "mode=$mode env=[$SNAPSHOT_SHARED_ENV] inputs=[$ids]")
}

# Print <mode>'s published result and succeed when it is private to this user,
# intact (its size and the SHA-256 of its document match the header), carries
# the current key, and its computation began less than
# FM_SNAPSHOT_SHARED_MAX_AGE seconds before <request-epoch> (or after it, but
# not after now); anything else is a miss that prints nothing. The record is
# read once, so the bytes checked are the bytes printed.
snapshot_shared_serve() {  # <mode> <request-epoch>
  local entry="$SNAPSHOT_SHARED_DIR/$1.result" request=$2 header key body start size sum digest now
  [ -n "$snapshot_shared_size" ] && [ -f "$entry" ] && [ ! -L "$entry" ] && [ -O "$entry" ] || return 1
  {
    IFS= read -r header && IFS= read -r key || return 1
    IFS= read -r -d '' body || :
  } < "$entry" || return 1
  case "$header" in
    "$SNAPSHOT_SHARED_HEADER "[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]" "*) ;;
    *) return 1 ;;
  esac
  start=${header#"$SNAPSHOT_SHARED_HEADER "}
  size=${start#* }
  sum=${size#* }
  size=${size%% *}
  start=${start%% *}
  case "$size" in ''|*[!0-9]*) return 1 ;; esac
  start=$((10#$start)) size=$((10#$size))
  [ "$size" = "$snapshot_shared_size" ] || return 1
  [ "$key" = "key $snapshot_shared_key" ] || return 1
  snapshot_shared_now now
  [ "$start" -le "$now" ] && [ $((request - start)) -lt "$FM_SNAPSHOT_SHARED_MAX_AGE" ] || return 1
  snapshot_shared_sha256_to digest < <(printf '%s' "$body") || return 1
  [ "$digest" = "$sum" ] || return 1
  printf '%s' "$body"
}

# Take <mode>'s computing lock without waiting. The lock is a kernel flock on
# <mode>.lock held through file descriptor 9 for the rest of this process, so
# exactly one caller holds it at a time and a holder that dies releases it.
snapshot_shared_lock_try() {
  perl -MFcntl=:flock -e 'open(my $f, ">&=", 9) or exit 2; flock($f, LOCK_EX | LOCK_NB) or exit 1; exit 0' \
    2>/dev/null || return 1
  SNAPSHOT_SHARED_LOCKED=1
}

# Set <var> to this process's start time, or "-" where it cannot be read.
snapshot_shared_starttime_to() {  # <var> <pid>
  if ! declare -F _fm_proc_starttime_to >/dev/null 2>&1; then
    # shellcheck source=bin/fm-wake-lib.sh
    . "$SCRIPT_DIR/fm-wake-lib.sh"
  fi
  _fm_proc_starttime_to "$1" "${FM_PROC_ROOT_OVERRIDE:-/proc}" "$2" 2>/dev/null || printf -v "$1" '%s' -
}

# Succeed while <pid> runs and, when <start> was recorded, still has that start
# time, so a reused pid never passes for its dead predecessor.
snapshot_shared_owner_alive() {  # <pid> <start|->
  local current
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
  kill -0 "$1" 2>/dev/null || return 1
  [ -n "$2" ] && [ "$2" != - ] || return 0
  snapshot_shared_starttime_to current "$1"
  [ "$current" = - ] || [ "$current" = "$2" ]
}

snapshot_shared_release() {
  [ -z "$SNAPSHOT_SHARED_TMP" ] || rm -f -- "$SNAPSHOT_SHARED_TMP" 2>/dev/null
  # Only the lock holder writes the computing record, so it may remove it.
  [ "$SNAPSHOT_SHARED_LOCKED" = 0 ] || [ -z "$SNAPSHOT_SHARED_INFO" ] || rm -f -- "$SNAPSHOT_SHARED_INFO" 2>/dev/null
  exec 9>&-
  SNAPSHOT_SHARED_TMP='' SNAPSHOT_SHARED_INFO='' SNAPSHOT_SHARED_LOCKED=0
}

# Compute <mode> once in a child run, holding its lock, publish it atomically
# when it succeeded, and print it with the child's exit status. Only the child's
# stdout is shared; its stderr reaches this caller directly.
snapshot_shared_compute() {  # <mode> <arg>
  local mode=$1 arg=$2 start rc=0 publish=0 size sum child header stale rest owner owner_start self_start
  snapshot_shared_now start
  snapshot_shared_starttime_to self_start "$$"
  # A caller killed outright leaves its temporary file; drop those whose owner,
  # identified by pid and process start time, is gone.
  for stale in "$SNAPSHOT_SHARED_DIR"/.*.tmp; do
    [ -f "$stale" ] || continue
    rest=${stale%.tmp}
    owner_start=${rest##*.}
    rest=${rest%.*}
    owner=${rest##*.}
    case "$owner" in ''|*[!0-9]*) continue ;; esac
    snapshot_shared_owner_alive "$owner" "$owner_start" || rm -f -- "$stale" 2>/dev/null
  done
  SNAPSHOT_SHARED_INFO="$SNAPSHOT_SHARED_DIR/$mode.computing"
  # The computing record lets waiters see whose computation runs and for which key.
  ( umask 077
    printf '%s %s %s %s\n' "$$" "$self_start" "$start" "$snapshot_shared_key" > "$SNAPSHOT_SHARED_INFO.$$" \
      && mv -f -- "$SNAPSHOT_SHARED_INFO.$$" "$SNAPSHOT_SHARED_INFO" ) 2>/dev/null || return 1
  SNAPSHOT_SHARED_TMP="$SNAPSHOT_SHARED_DIR/.$mode.$$.$self_start.tmp"
  printf -v header '%s %010d %020d %064d' "$SNAPSHOT_SHARED_HEADER" "$start" 0 0
  ( umask 077; printf '%s\nkey %s\n' "$header" "$snapshot_shared_key" > "$SNAPSHOT_SHARED_TMP" ) 2>/dev/null || return 1
  trap 'kill "$child" 2>/dev/null; snapshot_shared_release; exit 143' TERM
  trap 'kill "$child" 2>/dev/null; snapshot_shared_release; exit 130' INT
  trap 'kill "$child" 2>/dev/null; snapshot_shared_release; exit 129' HUP
  # The child must not hold the lock descriptor, or a straggler would keep it.
  SNAPSHOT_SHARED_RAN=1
  FM_SNAPSHOT_SHARED_INNER=1 "$BASH" "$SCRIPT_DIR/fm-fleet-snapshot.sh" "$arg" >> "$SNAPSHOT_SHARED_TMP" 9>&- &
  child=$!
  wait "$child" || rc=$?
  trap - TERM INT HUP
  if [ "$rc" -eq 0 ] && size=$(LC_ALL=C wc -c < "$SNAPSHOT_SHARED_TMP" 2>/dev/null) \
    && { IFS= read -r header; IFS= read -r header; snapshot_shared_sha256_to sum; } < "$SNAPSHOT_SHARED_TMP"; then
    size=${size//[!0-9]/}
    # Rewrite the fixed-width header in place with the complete file's size and
    # its document's digest.
    printf -v header '%s %010d %020d %s' "$SNAPSHOT_SHARED_HEADER" "$start" "$size" "$sum"
    printf '%s' "$header" 1<> "$SNAPSHOT_SHARED_TMP" 2>/dev/null && publish=1
  fi
  # The open descriptor keeps reading the record after the rename publishes it.
  # shellcheck disable=SC2094
  {
    IFS= read -r header
    IFS= read -r header
    [ "$publish" = 0 ] || mv -f -- "$SNAPSHOT_SHARED_TMP" "$SNAPSHOT_SHARED_DIR/$mode.result" 2>/dev/null
    cat
  } < "$SNAPSHOT_SHARED_TMP"
  snapshot_shared_release
  return "$rc"
}

# Serve or compute the shared result for <arg>, or return to run live in this
# process: sharing is off, its inputs or its directory cannot be proven, or
# another caller's computation cannot serve this request in time.
snapshot_shared_main() {  # <arg>
  local arg=$1 mode request now deadline owner owner_start started digest rc
  case "$arg" in
    --json) mode=json ;;
    --secondmate-home-summary) mode=secondmate-home-summary ;;
    --contribution-input) mode=contribution-input ;;
    *) return 0 ;;
  esac
  command -v perl >/dev/null 2>&1 || return 0
  snapshot_shared_now request
  [ -e "$SNAPSHOT_SHARED_DIR" ] || [ -L "$SNAPSHOT_SHARED_DIR" ] \
    || ( umask 077; mkdir -p -- "$SNAPSHOT_SHARED_DIR" ) 2>/dev/null || return 0
  snapshot_shared_dir_private || return 0
  snapshot_shared_key_read "$mode" || return 0
  snapshot_shared_serve "$mode" "$request" && exit 0
  [ ! -L "$SNAPSHOT_SHARED_DIR/$mode.lock" ] || return 0
  ( umask 077; : >> "$SNAPSHOT_SHARED_DIR/$mode.lock" ) 2>/dev/null || return 0
  [ -O "$SNAPSHOT_SHARED_DIR/$mode.lock" ] || return 0
  exec 9>> "$SNAPSHOT_SHARED_DIR/$mode.lock" || return 0
  deadline=$((request + FM_SNAPSHOT_SHARED_WAIT))
  while :; do
    if snapshot_shared_lock_try; then
      # A computation may have published while this caller waited.
      snapshot_shared_key_read "$mode" || { snapshot_shared_release; return 0; }
      snapshot_shared_serve "$mode" "$request" && { snapshot_shared_release; exit 0; }
      snapshot_shared_compute "$mode" "$arg"
      rc=$?
      # A computation that ran is this caller's answer; one that could not
      # start leaves this caller to compute live.
      [ "$SNAPSHOT_SHARED_RAN" = 0 ] || exit "$rc"
      snapshot_shared_release
      return 0
    fi
    # Another caller computes. Wait only while its result can still serve this
    # request: the same key as the inputs read now, begun recently enough.
    # A record whose owner is gone is a dead caller's leftover, not the lock
    # holder's, which writes its own as soon as it holds the lock.
    owner='' owner_start='' started='' digest=''
    read -r owner owner_start started digest _ 2>/dev/null < "$SNAPSHOT_SHARED_DIR/$mode.computing"
    if [ -n "$owner" ] && snapshot_shared_owner_alive "$owner" "$owner_start"; then
      [ "$digest" = "$snapshot_shared_key" ] || break
      case "$started" in
        ''|*[!0-9]*) break ;;
        *) [ $((request - started)) -lt "$FM_SNAPSHOT_SHARED_MAX_AGE" ] || break ;;
      esac
    fi
    snapshot_shared_now now
    [ "$now" -lt "$deadline" ] || break
    sleep 0.25
    snapshot_shared_key_read "$mode" || break
    snapshot_shared_serve "$mode" "$request" && exit 0
  done
  snapshot_shared_release
  return 0
}

if [ -n "${FM_SNAPSHOT_SHARED_INNER:-}" ]; then
  unset FM_SNAPSHOT_SHARED_INNER
elif [ "$FM_SNAPSHOT_SHARED_MAX_AGE" -gt 0 ] && [ "$#" -le 1 ]; then
  snapshot_shared_main "${1:---json}"
fi

SNAPSHOT_NOW=${FM_SNAPSHOT_NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
if [ -n "${FM_SNAPSHOT_NOW_EPOCH:-}" ]; then
  SNAPSHOT_EPOCH=$FM_SNAPSHOT_NOW_EPOCH
else
  SNAPSHOT_EPOCH=$(date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$SNAPSHOT_NOW" +%s 2>/dev/null \
    || date -u -d "$SNAPSHOT_NOW" +%s 2>/dev/null \
    || date +%s)
fi
case "$SNAPSHOT_EPOCH" in ''|*[!0-9]*) SNAPSHOT_EPOCH=$(date +%s) ;; esac
# The observation date gates captain-hold deferral: a `hold-until` date still in
# the future keeps a captain hold out of captain_actionable until it is due
# (tasks-axi's own contract: the hold is inactive on and after that date).
SNAPSHOT_TODAY=${SNAPSHOT_NOW%%T*}
case "$SNAPSHOT_TODAY" in
  [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) : ;;
  *) SNAPSHOT_TODAY=$(date -u +%Y-%m-%d) ;;
esac

# Print "<script ident>;<classifier ident>" for the code a cache key names, or
# nothing when either identity is unreadable or lacks sub-second times.
snapshot_code_ident() {
  local identities line script_ident='' lib_ident=''
  identities=$(snapshot_identity_lines "$SCRIPT_DIR/fm-fleet-snapshot.sh" "$SCRIPT_DIR/fm-classify-lib.sh")
  while IFS= read -r line; do
    snapshot_identity_parse "$line" || continue
    snapshot_ident_subsecond "$snapshot_ident" || return 0
    case "$snapshot_ident_path" in
      "$SCRIPT_DIR/fm-fleet-snapshot.sh") script_ident=$snapshot_ident ;;
      "$SCRIPT_DIR/fm-classify-lib.sh") lib_ident=$snapshot_ident ;;
    esac
  done <<EOF
$identities
EOF
  [ -n "$script_ident" ] && [ -n "$lib_ident" ] || return 0
  printf '%s;%s\n' "$script_ident" "$lib_ident"
}

# The row cache names the code that computed a row by this identity, taken once
# before any fold function is sourced; a run whose code identity later differs
# from it neither reads nor writes the cache (contract in the header).
SNAPSHOT_TASK_CACHE_CODE_START=$(snapshot_code_ident)

# Every read below is observational, so no backend read in this process tree,
# including fm-crew-state.sh's, may start or wait on a Herdr server.
export FM_BACKEND_HERDR_NO_START=1

# shellcheck source=bin/fm-backend.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-backend.sh"
# The classifier also loads fm_run_timed; reuse that bounded-execution owner.
# shellcheck source=bin/fm-classify-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-ff-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-ff-lib.sh"  # validate_secondmate_home: shared seeded-home boundary checks
# shellcheck source=bin/fm-landed-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-landed-lib.sh"  # FM_LANDED_JQ_DEFS: the shared landed selector
# shellcheck source=bin/fm-merge-authority-lib.sh
. "$SCRIPT_DIR/fm-merge-authority-lib.sh"
# shellcheck source=bin/fm-hold-reason-lib.sh
. "$SCRIPT_DIR/fm-hold-reason-lib.sh"

usage() {
  cat <<'EOF'
usage: fm-fleet-snapshot.sh --json
       fm-fleet-snapshot.sh --secondmate-home-summary

Print a structured snapshot of the firstmate fleet.
JSON is the stable machine-readable output contract. The default snapshot
refreshes only its parent-side remote-summary cache, its per-task row cache, and
its shared result as observational side effects.
Every output mode is shared by concurrent and back-to-back callers through
state/fleet-snapshot-shared between callers with identical FM_* settings and
an identical PATH, HOME, and terminal-backend socket environment (the header
lists every name): a result is served only while none of the code, the
backlog, data/secondmates.md, contributions and their review-bot config, or
the task and decision state records listed in the header changed since its computation began, and that
computation began less than FM_SNAPSHOT_SHARED_MAX_AGE seconds (default and
ceiling 15; 0 turns sharing off) before the call. Every other input (live
endpoints, reports, worktrees, remote and child homes) may be up to that bound
old. A caller finding
another computation in progress waits for it up to FM_SNAPSHOT_SHARED_WAIT
seconds (default 90), and stops waiting as soon as its own inputs differ. Any
unprovable, damaged, or non-private shared result means a live computation.

--contribution-input emits the canonical local backlog/tasks ownership pair only,
without worker observations or cross-home collection.

--secondmate-home-summary emits the bounded structured summary used after a
validated registered-home handoff. It is local-only, skips nested secondmate
aggregation, includes generated_epoch for freshness arithmetic, and marks
inventory contradictions or unavailable child state invalid.
kind=secondmate meta records are not child inventory for unowned_current or
terminal_in_flight; they never have backlog rows.
Its invalidity object names the normalized failure kind and affected ids.
Actionable tasks-axi captain holds appear as decisions_open and stay visible in
queued with hold_reason, hold_kind, hold_until,
hold_bucket, hold_age_days, and plural blocker fields for downstream
projections. A captain hold is actionable only when every blocker is Done, any
hold-until date has arrived, and an undated hold remains below the aging threshold.
Cross-home collection uses FM_SNAPSHOT_SECONDMATES (default 20, 0 lifts the
count bound) and FM_SNAPSHOT_SECONDMATE_MAX_BYTES.
Every sampled remote home's state/home-summary.json is fetched concurrently
under one FM_SNAPSHOT_BUDGET (default 5 seconds), with a valid prior copy under
FM_SNAPSHOT_CACHE_DIR used when the live read fails, is invalid, or consumes the
budget. Every ledger and cached copy must declare the current hold-classifier
schema, even when it contains no captain holds; older summaries are rejected. A
home with neither a valid current ledger nor a valid current cached copy is
reported unreadable with the reason; collection never computes a summary in
that home.
Each local per-task current-state read is bounded by FM_SNAPSHOT_CREW_STATE_TIMEOUT
(default 10 seconds); a read that hits the bound reports state unknown. Local task
observations run in batches of up to FM_SNAPSHOT_LOCAL_READ_CONCURRENCY tasks
(default 8), each task's status-history fold and row composition running in its
own observation worker, and each batch waits for its slowest task before the next
batch starts. The bounded current-state read scans the task's whole status
history on every run; the status-history fold is reused from
state/fleet-snapshot-task-cache while the task's metadata and status files are
unchanged.
Remote secondmate endpoint liveness is not probed by this command.
Terminal contradiction evidence uses
FM_SNAPSHOT_TERMINAL_LINES, FM_SNAPSHOT_TERMINAL_BYTES, and
FM_SNAPSHOT_TERMINAL_TIMEOUT and never becomes canonical current state.
Parent activity evidence uses FM_SNAPSHOT_PARENT_ACTIVITY_LINES,
FM_SNAPSHOT_PARENT_ACTIVITY_BYTES, FM_SNAPSHOT_PARENT_ACTIVITIES, and
FM_SNAPSHOT_PARENT_ACTIVITY_TIMEOUT, with truncation disclosed in the result.
The registered secondmate table uses FM_SNAPSHOT_REGISTRY_LINES,
FM_SNAPSHOT_REGISTRY_BYTES, FM_SNAPSHOT_REGISTRY_RECORDS, and
FM_SNAPSHOT_REGISTRY_TIMEOUT, with unavailability and truncation disclosed.
Every captain hold carries hold_bucket, decided only from structured fields and
never from hold reason or body prose: "blocked", "dated", "aged", or "live".
An undated hold ages once its hold-set timestamp is at least
FM_SNAPSHOT_UNDATED_HOLD_AGE_DAYS old (default 14; 0 ages every hold with a
non-negative computed age); legacy holds without a stamp fall back to their
since date, and the recorded answer --defer-until (the keyed intake's defer
mode) remains the durable deferral.
EOF
}

OUTPUT_MODE=json
case "${1:---json}" in
  --json) ;;
  --secondmate-home-summary) OUTPUT_MODE=secondmate-home-summary ;;
  --contribution-input) OUTPUT_MODE=contribution-input ;;
  -h|--help) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac

command -v jq >/dev/null 2>&1 || { echo "fm-fleet-snapshot: jq not found" >&2; exit 1; }

meta_value() {  # <meta-file> <key>
  fm_meta_get "$1" "$2"
}

# A local crew-state read is bounded so one slow child cannot extend this
# snapshot without limit. Remote secondmate endpoint liveness is never read here.
# A local read that hits the bound folds to state unknown.
crew_state_json() {  # <id> [<captured-meta>] [<captured-status>]
  local id=$1 captured_meta=${2:-} captured_status=${3:-} raw rest state source detail sep
  # Assignments before the function call reach the read's environment without
  # an extra env process.
  raw=$(
    FM_ROOT_OVERRIDE="$FM_ROOT" FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
      FM_CREW_STATE_META_OVERRIDE="$captured_meta" FM_CREW_STATE_STATUS_OVERRIDE="$captured_status" \
      FM_DATA_OVERRIDE="$DATA" FM_PROJECTS_OVERRIDE="$PROJECTS" FM_CONFIG_OVERRIDE="$CONFIG" \
      fm_run_timed "$FM_SNAPSHOT_CREW_STATE_TIMEOUT" "$SCRIPT_DIR/fm-crew-state.sh" "$id" 2>/dev/null || true
  )
  raw=${raw%%$'\n'*}
  sep=' · '
  state=unknown
  source=none
  detail=
  case "$raw" in
    state:\ *"$sep"source:\ *)
      rest=${raw#state: }
      state=${rest%%"$sep"source: *}
      rest=${rest#*"$sep"source: }
      case "$rest" in
        *"$sep"*) source=${rest%%"$sep"*}; detail=${rest#*"$sep"} ;;
        *) source=$rest ;;
      esac
      ;;
  esac
  jq -n --arg raw "$raw" --arg state "$state" --arg source "$source" --arg detail "$detail" \
    '{state:$state,source:$source,detail:$detail,raw:$raw}'
}

# File-derived last-event fields; the observation-time age is status_event_age's.
status_event_fields() {  # <observed-status-log>; sets event_* (not the age) for the task row
  local log=$1 line
  event_present=false event_raw='' event_verb='' event_note='' event_epoch=null
  if [ -f "$log" ]; then
    event_present=true
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in *[![:space:]]*) event_raw=$line ;; esac
    done < "$log"
    status_line_verb "$event_raw" event_verb
    event_note=$(status_line_note "$event_raw")
    event_epoch=$(status_line_at_epoch "$event_raw") || event_epoch=null
  fi
}

# A future event time leaves the age unknown rather than clamped to zero.
status_event_age() {  # <event-epoch|null>; sets event_age at SNAPSHOT_EPOCH, or null
  event_age=null
  if [ "$1" != null ] && [ "$1" -le "$SNAPSHOT_EPOCH" ]; then
    event_age=$((SNAPSHOT_EPOCH - $1))
  fi
}

first_pr_url_in_file() {  # <file>
  [ -f "$1" ] || return 1
  grep -Eo 'https?://[^[:space:])"]+/pull/[0-9]+' "$1" 2>/dev/null | head -1
}

# Isolate this read-only projection from the fleet collector's shell state.
backlog_json() (  # [<backlog-path>] - defaults to this home's $BACKLOG
  local backlog=${1:-$BACKLOG}
  if [ ! -f "$backlog" ]; then
    jq -n --arg path "$backlog" '{path:$path,present:false,records:[]}'
    return 0
  fi

  set -o pipefail
  # shellcheck disable=SC2094
  jq -Rn --arg path "$backlog" --arg today "$SNAPSHOT_TODAY" --arg now "$SNAPSHOT_NOW" \
    --argjson age_days "$FM_SNAPSHOT_UNDATED_HOLD_AGE_DAYS" '
    def trim: gsub("^[[:space:]]+|[[:space:]]+$"; "");
    def timestamp_epoch($d):
      if ($d | type) != "string" then null
      elif ($d | test("T")) then try ($d | fromdateiso8601) catch null
      else try (($d + "T00:00:00Z") | fromdateiso8601) catch null end;
    def days_between($from; $to):
      (timestamp_epoch($from)) as $a
      | (timestamp_epoch($to)) as $b
      | if $a == null or $b == null then null
        else (($b - $a) / 86400 | floor) end;
    def section_state:
      if . == "In flight" then "in_flight"
      elif . == "Queued" then "queued"
      elif . == "Done" then "done"
      else null end;
    def cap($rest; $re):
      (((($rest | capture($re)?) // {}) | .v) // null) as $v
      | if $v == null then null else ($v | trim) end;
    def metadata($rest; $key):
      cap($rest; ".*(?:\\(|,[[:space:]]*)" + $key + ":[[:space:]]*(?<v>[^,)]*)");
    # LOAD-BEARING, do not remove as a duplicate definition of the kind field.
    # tasks-axi 0.2.5 omits the (kind: ...) metadata when a title starts with
    # uppercase SCOUT or SHIP at a JavaScript word boundary (ASCII letters,
    # digits, and underscore are word characters), so those rows carry no
    # explicit kind to read. Without this fallback a scout whose title starts
    # with SCOUT reports kind null, its
    # recorded report stops counting as a delivery, and it drops out of Recently
    # Landed - the defect this selector exists to fix. Pinned by
    # the producer word-boundary regression in tests/fm-bearings-snapshot.test.sh.
    def kind_of($rest):
      metadata($rest; "kind") as $kind
      | if $kind != null then $kind
        elif ($rest | test("^SCOUT(?![A-Za-z0-9_])")) then "scout"
        elif ($rest | test("^SHIP(?![A-Za-z0-9_])")) then "ship"
        else null end;
    def hold_metadata($rest):
      cap($rest; ".*\\(hold:[[:space:]]*(?<v>[^)]*)");
    def metadata_word($rest; $key):
      cap($rest; ".*(?:\\(|,[[:space:]]*)" + $key + "[[:space:]]+(?<v>[^,)]*)");
    def url_pattern: "https?://[^[:space:])\"<>]+";
    def wrapped_url_pattern: "<?" + url_pattern + ">?";
    def links($rest): [$rest | scan(url_pattern)];
    def strip_trailing_metadata:
      reduce range(0; 20) as $_ (.;
        sub("[[:space:]]*\\([[:space:]]*(?:(?:repo|kind|priority|hold|hold-kind|hold-until):[[:space:]]*[^)]*|(?:since|merged|reported|done)[[:space:]]+[^)]*)[[:space:]]*\\)[[:space:]]*$"; ""));
    def strip_title_artifacts:
      sub("[[:space:]]+-[[:space:]]+data/[^[:space:])]+/report\\.md$"; "")
      | sub("[[:space:]]+data/[^[:space:])]+/report\\.md$"; "")
      | sub("[[:space:]]+-[[:space:]]+local main$"; "")
      | sub("[[:space:]]+local main$"; "")
      | sub("[[:space:]]+-[[:space:]]*$"; "");
    def clean_title:
      strip_trailing_metadata
      | strip_title_artifacts
      | gsub("[[:space:]]+"; " ")
      | trim;
    def title_of($rest):
      $rest
      | gsub(wrapped_url_pattern; "")
      | sub("[[:space:]]*blocked-by:[[:space:]]+[^[:space:])]+[[:space:]]+-[[:space:]]+.*$"; "")
      | gsub("[[:space:]]*blocked-by:[[:space:]]+[^[:space:]]+"; "")
      | clean_title;
    def blocked_by_ids($rest):
      [ $rest | scan("blocked-by:[[:space:]]+(?<id>[^[:space:])]+)") | .[0] ]
      | reduce .[] as $id ([]; if index($id) == null then . + [$id] else . end);
    def blocked_reason($rest):
      cap($rest; ".*blocked-by:[[:space:]]*[^[:space:])]+[[:space:]]+-[[:space:]]*(?<v>.*)$") as $reason
      | if $reason == null then null
        else ($reason | clean_title | if . == "" then null else . end)
        end;
    def local_note($rest):
      cap(($rest | strip_trailing_metadata); ".*(?:^|[[:space:]]+-[[:space:]]+|[[:space:]])(?<v>local main)$");
    def completion($rest):
      (metadata_word($rest; "merged")) as $merged
      | (metadata_word($rest; "reported")) as $reported
      | (metadata_word($rest; "done")) as $done
      | if $merged != null then {verb:"merged",date:$merged}
        elif $reported != null then {verb:"reported",date:$reported}
        elif $done != null then {verb:"done",date:$done}
        else {verb:null,date:null} end;
    def row_match($line):
      (($line | capture("^[-*][[:space:]]+\\[(?<check>[ xX])\\][[:space:]]+(?<id>[^[:space:]]+)[[:space:]]+-[[:space:]]+(?<rest>.*)$")?) //
       (($line | capture("^[-*][[:space:]]+\\*\\*(?<id>[^*]+)\\*\\*[[:space:]]+-[[:space:]]+(?<rest>.*)$")?)
        | if . == null then null else . + {check:" "} end));
    def structured_row($line):
      ($line | test("^[-*][[:space:]]+\\[[ xX]\\][[:space:]]+[^[:space:]]+[[:space:]]+-[[:space:]]+"))
      or ($line | test("^[-*][[:space:]]+\\*\\*[^*]+\\*\\*[[:space:]]+-[[:space:]]+"));
    def parse_row($line; $section; $order):
      row_match($line) as $m
      | if $m == null then
          {order:$order,state:$section,structured:false,id:null,raw:$line,body_lines:[],body_excerpt:null}
        else
          ($m.rest) as $rest
          | {order:$order,
             state:$section,
             structured:true,
             id:($m.id | trim),
             checked:($m.check | test("[xX]")),
             title:title_of($rest),
             repo:metadata($rest; "repo"),
             kind:kind_of($rest),
             priority:metadata($rest; "priority"),
             hold_reason:hold_metadata($rest),
             hold_kind:metadata($rest; "hold-kind"),
             hold_until:metadata($rest; "hold-until"),
             hold_set:null,
             blocked_by:cap($rest; ".*blocked-by:[[:space:]]*(?<v>[^[:space:])]+).*"),
             blocked_by_ids:blocked_by_ids($rest),
             blocked_reason:blocked_reason($rest),
             since:metadata_word($rest; "since"),
             merged:metadata_word($rest; "merged"),
             reported:metadata_word($rest; "reported"),
             done:metadata_word($rest; "done"),
             completion:completion($rest),
             links:links($rest),
             pr_url:((links($rest) | map(select(test("/pull/[0-9]+"))) | .[0]) // null),
             report_path:cap($rest; ".*(?<v>data/[^[:space:])]+/report\\.md).*"),
             local_note:local_note($rest),
             raw:$line,
             body_lines:[],
             body_excerpt:null}
        end;
    reduce inputs as $line
      ({path:$path,present:true,records:[],section:null,order:0};
       if ($line | test("^##[[:space:]]+")) then
         .section = (($line | sub("^##[[:space:]]+";"") | trim) | section_state)
       elif .section == null or ($line | trim) == "" then
         .
       elif structured_row($line) then
         .order += 1
         | .records += [parse_row($line; .section; .order)]
       elif ((.records | length) > 0 and (.records[-1].structured == true) and ($line | test("^[[:space:]]+"))) then
         ($line | trim) as $body
         | if $body == "" then .
           else .records[-1].body_lines += [$body] end
       else
         .order += 1
         | .records += [{order:.order,state:.section,structured:false,id:null,raw:$line,body_lines:[],body_excerpt:null}]
       end)
    | .records |= map(
        if (.body_lines | length) > 0 then
          .hold_set = cap(.body_lines[0]; "^Captain hold set:[[:space:]]*(?<v>[0-9]{4}-[0-9]{2}-[0-9]{2}(?:T[0-9]{2}:[0-9]{2}:[0-9]{2}Z)?)$")
          | .local_note = (.local_note
              // (if any(.body_lines[];
                    test("^Resolution recorded by fm-(captain|decision)-hold\\.$"))
                  then null
                  else cap(.body_lines[-1]; "^(?<v>local main)$")
                  end))
          | .body_excerpt = ((.body_lines | join(" "))[:240])
        else . end)
    | .records as $records
    | (reduce ($records[] | select(.structured)) as $record ({};
         .[$record.id] = ((.[$record.id] // true) and ($record.state == "done")))) as $resolved_ids
    | .records |= map(
        if .structured then
          . as $record
          | .unresolved_blocker_ids = [
              $record.blocked_by_ids[] as $blocker
              | select($resolved_ids[$blocker] != true)
              | $blocker
            ]
          | .current_role =
              (if .state == "in_flight" and .hold_reason != null and .hold_kind != null then "held"
               elif .state == "in_flight" and .kind == "program" then "program"
               elif .state == "in_flight" then "worker"
               elif .state == "queued" then "queued"
               else "done" end)
          | .requires_child_metadata = (.current_role == "worker")
          | .hold_age_days = days_between((.hold_set // .since); $now)
          | .hold_bucket =
              (if .hold_kind != "captain" or .hold_reason == null or .state == "done" then null
               elif (.unresolved_blocker_ids | length) > 0 then "blocked"
               elif .hold_until != null and .hold_until > $today then "dated"
               elif .hold_until == null and .hold_age_days != null
                    and .hold_age_days >= $age_days then "aged"
               else "live" end)
          | .captain_actionable = (.hold_bucket == "live")
        else . end)
    | del(.section,.order)
  ' < "$backlog" | fm_hold_reason_decode_stream json
)

SNAPSHOT_TASK_DIR=
SNAPSHOT_TASK_METAS=()
SNAPSHOT_TASK_META_COUNT=0

snapshot_task_cleanup() {
  [ -z "$SNAPSHOT_TASK_DIR" ] || rm -rf -- "$SNAPSHOT_TASK_DIR"
  SNAPSHOT_TASK_DIR=
  SNAPSHOT_TASK_METAS=()
  SNAPSHOT_TASK_KEYS=()
  SNAPSHOT_TASK_META_COUNT=0
}

snapshot_wait_current_reads() {  # <pid>...
  local pid rc=0
  for pid in "$@"; do
    wait "$pid" || rc=1
  done
  return "$rc"
}

snapshot_capture_optional() {  # <source> <destination>
  local source=$1 destination=$2
  [ -f "$source" ] || return 0
  cp -p -- "$source" "$destination" && return 0
  # Teardown may remove an optional observation after the existence check.
  if [ ! -e "$source" ]; then
    rm -f -- "$destination"
    return 0
  fi
  return 1
}

snapshot_mark_optional_present() {  # <source> <destination>
  local source=$1 destination=$2
  [ -f "$source" ] || return 0
  : > "$destination"
}

# fm_meta_get's last-value read into <var> without a command substitution.
snapshot_meta_value_to() {  # <var> <meta-file> <key>
  local line found=''
  if [ -f "$2" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in "$3="*) found=${line#*=} ;; esac
    done < "$2" 2>/dev/null || true
  fi
  printf -v "$1" '%s' "$found"
}

snapshot_task_generation_is_current() {  # <captured-meta> <id>
  local captured_meta=$1 id=$2 current_meta captured_gen current_gen captured_contents current_contents
  current_meta="$STATE/$id.meta"
  [ -f "$current_meta" ] || return 1
  snapshot_meta_value_to captured_gen "$captured_meta" spawn_gen
  if [ -n "$captured_gen" ]; then
    snapshot_meta_value_to current_gen "$current_meta" spawn_gen
    [ "$current_gen" = "$captured_gen" ]
  else
    # Legacy metadata has no generation token. Exact equality is the strongest
    # available identity check and still detects ordinary teardown/relaunches.
    captured_contents=$(<"$captured_meta") || return 1
    current_contents=$(<"$current_meta") || return 1
    [ "$current_contents" = "$captured_contents" ]
  fi
}

# --- per-task row cache (contract in the header) ------------------------------
SNAPSHOT_TASK_CACHE_HEADER='fm-fleet-snapshot-task-cache v1'
# One JSON string, and the cached open-decision array built from it.
SNAPSHOT_TASK_CACHE_JSON_STRING_RE='"([^"\\[:cntrl:]]|\\["\\/bfnrt]|\\u[0-9a-fA-F]{4})*"'
SNAPSHOT_TASK_CACHE_OPEN_OBJ_RE='\{"key":'"$SNAPSHOT_TASK_CACHE_JSON_STRING_RE"',"verb":'"$SNAPSHOT_TASK_CACHE_JSON_STRING_RE"',"summary":'"$SNAPSHOT_TASK_CACHE_JSON_STRING_RE"'\}'
SNAPSHOT_TASK_CACHE_OPEN_RE='^\[('"$SNAPSHOT_TASK_CACHE_OPEN_OBJ_RE"'(,'"$SNAPSHOT_TASK_CACHE_OPEN_OBJ_RE"')*)?\]$'
SNAPSHOT_TASK_CACHE_DIR=$STATE/fleet-snapshot-task-cache
SNAPSHOT_TASK_CACHE_KEYS=()
SNAPSHOT_TASK_KEYS=()

# Succeed when <key> still ends with the current identities of the task's live
# metadata and status files, built under the same rules as
# snapshot_task_cache_keys.
snapshot_task_cache_key_current() {  # <key> <meta> <status>
  local key=$1 meta=$2 status=$3 identities line meta_ident='' status_ident=''
  [ -n "$key" ] || return 1
  identities=$(snapshot_identity_lines "$meta" "$status")
  while IFS= read -r line; do
    snapshot_identity_parse "$line" || continue
    case "$snapshot_ident_path" in
      "$meta") meta_ident=$snapshot_ident ;;
      "$status") status_ident=$snapshot_ident ;;
    esac
  done <<EOF
$identities
EOF
  [ -n "$meta_ident" ] || return 1
  if [ -z "$status_ident" ]; then
    [ ! -e "$status" ] || return 1
    status_ident=absent
  fi
  [ "${key%" meta=$meta_ident status=$status_ident"}" != "$key" ]
}

# Fill SNAPSHOT_TASK_CACHE_KEYS[i] with the cache key of the i-th metadata path
# argument, or with an empty key (no caching for that task) when any existing
# input's identity could not be read. Identities are read before any input is
# captured, and each worker checks them again with
# snapshot_task_cache_key_current after its capture before trusting a hit.
snapshot_task_cache_keys() {  # <meta>...
  local resolve held reserved version code_ident='' identities line path ident index=0 expect=0 count
  local -a files=() file_idents=()
  SNAPSHOT_TASK_CACHE_KEYS=()
  resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
  held=${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}
  reserved=${FM_CLASSIFY_RESERVED_KEY_PREFIXES:-$FM_CLASSIFY_RESERVED_KEY_PREFIXES_DEFAULT}
  version="fold=$FM_OPEN_DECISIONS_FOLD_VERSION resolve=$resolve held=$held reserved=$reserved"
  case "$version" in *$'\n'*) return 0 ;; esac
  files=("$SCRIPT_DIR/fm-fleet-snapshot.sh" "$SCRIPT_DIR/fm-classify-lib.sh")
  for path in "$@"; do
    files[${#files[@]}]=$path
    files[${#files[@]}]=${path%.meta}.status
  done
  count=${#files[@]}
  identities=$(snapshot_identity_lines "${files[@]}")
  # stat prints existing files in argument order, so one forward walk pairs
  # every output line with its argument; an argument it skipped stays empty.
  while IFS= read -r line; do
    snapshot_identity_parse "$line" || continue
    path=$snapshot_ident_path
    ident=$snapshot_ident
    while [ "$expect" -lt "$count" ] && [ "${files[expect]}" != "$path" ]; do
      expect=$((expect + 1))
    done
    [ "$expect" -lt "$count" ] || break
    file_idents[expect]=$ident
    expect=$((expect + 1))
  done <<EOF
$identities
EOF
  [ -n "${file_idents[0]:-}" ] && [ -n "${file_idents[1]:-}" ] || return 0
  code_ident="${file_idents[0]};${file_idents[1]}"
  [ -n "$SNAPSHOT_TASK_CACHE_CODE_START" ] && [ "$code_ident" = "$SNAPSHOT_TASK_CACHE_CODE_START" ] \
    || return 0
  index=0
  while [ "$index" -lt "$#" ]; do
    local meta_i=$((2 + index * 2)) status_i=$((3 + index * 2)) meta_ident status_ident
    meta_ident=${file_idents[meta_i]:-}
    status_ident=${file_idents[status_i]:-}
    if [ -z "$meta_ident" ] || ! snapshot_ident_subsecond "$meta_ident"; then
      SNAPSHOT_TASK_CACHE_KEYS[index]=''
    elif [ -n "$status_ident" ] && ! snapshot_ident_subsecond "$status_ident"; then
      SNAPSHOT_TASK_CACHE_KEYS[index]=''
    else
      if [ -z "$status_ident" ]; then
        if [ -e "${files[status_i]}" ]; then
          SNAPSHOT_TASK_CACHE_KEYS[index]=''
          index=$((index + 1))
          continue
        fi
        status_ident=absent
      fi
      SNAPSHOT_TASK_CACHE_KEYS[index]="$version code=$code_ident meta=$meta_ident status=$status_ident"
    fi
    index=$((index + 1))
  done
}

# Load a cached entry whose key matches exactly into the cached_* variables.
# Any deviation from the exact record shape is a miss.
snapshot_task_cache_read() {  # <id> <key>
  local entry="$SNAPSHOT_TASK_CACHE_DIR/$1.entry" key=$2 line field n=0 extra
  [ -n "$key" ] && [ -f "$entry" ] && [ ! -L "$entry" ] || return 1
  cached_event_present='' cached_event_raw='' cached_event_verb='' cached_event_note=''
  cached_event_epoch='' cached_pr_from_status='' cached_open_decisions=''
  {
    for field in header key event_present event_raw event_verb event_note event_epoch \
      pr_from_status open_decisions end; do
      IFS= read -r line || return 1
      n=$((n + 1))
      case "$field" in
        header) [ "$line" = "$SNAPSHOT_TASK_CACHE_HEADER" ] || return 1 ;;
        key|end) [ "$line" = "$field $key" ] || return 1 ;;
        *)
          case "$line" in "$field "*) ;; *) return 1 ;; esac
          printf -v "cached_$field" '%s' "${line#"$field "}"
          ;;
      esac
    done
    IFS= read -r extra && return 1
    [ -z "${extra:-}" ] || return 1
  } < "$entry" || return 1
  case "$cached_event_present" in true|false) ;; *) return 1 ;; esac
  case "$cached_event_epoch" in null) ;; ''|*[!0-9]*) return 1 ;; esac
  case "$cached_open_decisions" in \[*\]) ;; *) return 1 ;; esac
  [ "$n" -eq 10 ] || return 1
  # The row is rendered with --argjson, so an invalid payload would abort every
  # snapshot until the inputs change. Accept only the exact compact shape the
  # fold writes, an array of {key,verb,summary} JSON strings, without a fork.
  [[ $cached_open_decisions =~ $SNAPSHOT_TASK_CACHE_OPEN_RE ]]
}

# Best effort: a failed write leaves the next run uncached for this task.
snapshot_task_cache_write() {  # <id> <key> <present> <raw> <verb> <note> <epoch> <pr> <open-json>
  local id=$1 key=$2 dir=$SNAPSHOT_TASK_CACHE_DIR value tmp
  [ -n "$key" ] || return 0
  # Code replaced after this run sourced its fold: never store its rows.
  [ "$(snapshot_code_ident)" = "$SNAPSHOT_TASK_CACHE_CODE_START" ] || return 0
  for value in "$@"; do
    case "$value" in *$'\n'*) return 0 ;; esac
  done
  [ -d "$dir" ] || mkdir -p -- "$dir" 2>/dev/null || return 0
  tmp=$(mktemp "$dir/.$id.XXXXXX" 2>/dev/null) || return 0
  if printf '%s\n' "$SNAPSHOT_TASK_CACHE_HEADER" "key $key" "event_present $3" "event_raw $4" \
      "event_verb $5" "event_note $6" "event_epoch $7" "pr_from_status $8" \
      "open_decisions $9" "end $key" > "$tmp" 2>/dev/null \
    && mv -f -- "$tmp" "$dir/$id.entry" 2>/dev/null; then
    return 0
  fi
  rm -f -- "$tmp" 2>/dev/null
  return 0
}

# Drop entries for tasks outside this run's inventory and temporary files a
# killed writer left behind. A concurrent run that loses a temporary file this
# way only skips that one write.
snapshot_task_cache_prune() {
  local dir=$SNAPSHOT_TASK_CACHE_DIR entry name
  [ -d "$dir" ] || return 0
  for entry in "$dir"/*.entry "$dir"/.*.??????; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    name=${entry##*/}
    case "$name" in
      .*) rm -f -- "$entry" 2>/dev/null ;;
      *) [ -e "$SNAPSHOT_TASK_DIR/${name%.entry}.meta" ] || rm -f -- "$entry" 2>/dev/null ;;
    esac
  done
  return 0
}

prefetch_task_observations() {  # <meta> <id> [<cache-key>]
  local meta=$1 id=$2 remote_host current_file endpoint_file current_pid='' current_rc=0
  local status_log status_capture report_path report_capture open_file
  local kind='' backend='' target='' window='' terminal='' t3_thread_id='' line
  local endpoint_exists=null agent_alive=not_checked generation_current=1
  remote_host=''
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      remote_host=*) remote_host=${line#*=} ;;
      kind=*) kind=${line#*=} ;;
      backend=*) backend=${line#*=} ;;
      window=*) window=${line#*=} ;;
      terminal=*) terminal=${line#*=} ;;
      t3_thread_id=*) t3_thread_id=${line#*=} ;;
    esac
  done < "$meta"
  backend=${backend:-tmux}
  target=$window
  if [ "$backend" = orca ] && [ -n "$terminal" ]; then target=$terminal; fi
  if [ "$backend" = t3code ] && [ -n "$t3_thread_id" ]; then target=$t3_thread_id; fi

  current_file="$SNAPSHOT_TASK_DIR/$id.json"
  endpoint_file="$SNAPSHOT_TASK_DIR/$id.endpoint"
  open_file="$SNAPSHOT_TASK_DIR/$id.open-decisions"
  status_log="$STATE/$id.status"
  status_capture="$SNAPSHOT_TASK_DIR/$id.status"
  report_path="$DATA/$id/report.md"
  report_capture="$SNAPSHOT_TASK_DIR/$id.report"
  [ -n "$kind" ] || kind=ship

  snapshot_task_generation_is_current "$meta" "$id" || generation_current=0
  if [ "$generation_current" = 1 ]; then
    snapshot_capture_optional "$status_log" "$status_capture" || current_rc=1
    snapshot_mark_optional_present "$report_path" "$report_capture" || current_rc=1
  fi

  if [ -n "$remote_host" ]; then
    jq -n '{state:"unknown",source:"none",detail:"remote endpoint liveness not collected by fleet snapshot",raw:""}' \
      > "$current_file" || current_rc=1
    agent_alive=unknown
  elif [ "$generation_current" = 1 ]; then
    crew_state_json "$id" "$meta" "$status_capture" > "$current_file" &
    current_pid=$!

    if [ -n "$target" ]; then
      if fm_backend_target_exists "$backend" "$target" "fm-$id" >/dev/null 2>&1; then
        endpoint_exists=true
      else
        endpoint_exists=false
      fi
      if [ "$kind" = secondmate ]; then
        agent_alive=$(fm_backend_agent_alive "$backend" "$target" 2>/dev/null || printf unknown)
      fi
    fi
  else
    jq -n '{state:"unknown",source:"none",detail:"task generation changed during snapshot",raw:""}' \
      > "$current_file" || current_rc=1
    agent_alive=unknown
  fi

  # The whole-stream open-decision fold costs time proportional to the task's
  # status history, so it runs here while the bounded current-state read is
  # still outstanding rather than after every read has finished. A cached entry
  # whose key still matches both input files replaces the fold and the other
  # file-derived row parts.
  SNAPSHOT_ROW_CACHE_KEY=
  SNAPSHOT_ROW_CACHE_HIT=0
  if [ "$generation_current" = 1 ]; then
    SNAPSHOT_ROW_CACHE_KEY=${3:-}
    snapshot_task_cache_key_current "$SNAPSHOT_ROW_CACHE_KEY" "$STATE/$id.meta" "$status_log" \
      || SNAPSHOT_ROW_CACHE_KEY=
    snapshot_task_cache_read "$id" "$SNAPSHOT_ROW_CACHE_KEY" && SNAPSHOT_ROW_CACHE_HIT=1
  fi
  if [ "$SNAPSHOT_ROW_CACHE_HIT" = 0 ]; then
    status_open_decisions "$status_capture" "$kind" > "$open_file" || current_rc=1
  fi
  [ -z "$current_pid" ] || wait "$current_pid" || current_rc=1
  # All mutable observations must belong to the metadata generation captured in
  # the manifest. If teardown/relaunch raced any read, discard the whole sample.
  if ! snapshot_task_generation_is_current "$meta" "$id"; then
    SNAPSHOT_ROW_CACHE_KEY=
    SNAPSHOT_ROW_CACHE_HIT=0
    rm -f -- "$status_capture" "$report_capture"
    : > "$open_file" || current_rc=1
    jq -n '{state:"unknown",source:"none",detail:"task generation changed during snapshot",raw:""}' \
      > "$current_file" || current_rc=1
    endpoint_exists=null
    agent_alive=unknown
  fi
  printf 'endpoint_exists=%s\nagent_alive=%s\n' "$endpoint_exists" "$agent_alive" > "$endpoint_file" || current_rc=1
  [ "$current_rc" -eq 0 ] || return "$current_rc"
  task_json_row "$meta" "$id" > "$SNAPSHOT_TASK_DIR/$id.row"
}

# Each task's observations and row composition are independent of every other
# task's. Start each task's current-state and endpoint reads together, fold its
# status history while they run, and compose its row in the same worker. Workers
# run in batches of up to FM_SNAPSHOT_LOCAL_READ_CONCURRENCY tasks and each batch
# waits for its slowest task, so a fleet pays its slowest task once per batch
# rather than every task's no-mistakes response window and status history in
# series, while every command bound remains owned by fm-timeout-lib.sh. The
# status-history fold runs only on a row-cache miss, when the task's metadata or
# status changed; the bounded current-state read still scans the task's whole
# history on every run, so a batch's cost still grows with its longest history.
prefetch_task_current_states() {
  local meta captured_meta id key active=0 index=0 glob_index=0 rc=0
  local -a pids=() glob_metas=()
  snapshot_task_cleanup
  SNAPSHOT_TASK_DIR=$(umask 077; mktemp -d "${TMPDIR:-/tmp}/fm-fleet-tasks.XXXXXX") || return 1
  for meta in "$STATE"/*.meta; do
    [ -e "$meta" ] || continue
    glob_metas[${#glob_metas[@]}]=$meta
  done
  snapshot_task_cache_keys ${glob_metas[@]+"${glob_metas[@]}"}
  # Keep the metadata generation that selected each task beside its observations.
  # Publishers replace metadata atomically, so copying before workers start gives
  # composition one coherent task manifest even if publication or teardown races it.
  while [ "$glob_index" -lt "${#glob_metas[@]}" ]; do
    meta=${glob_metas[glob_index]}
    key=${SNAPSHOT_TASK_CACHE_KEYS[glob_index]:-}
    glob_index=$((glob_index + 1))
    id=${meta##*/}
    id=${id%.meta}
    captured_meta="$SNAPSHOT_TASK_DIR/$id.meta"
    if ! cp -- "$meta" "$captured_meta" 2>"$captured_meta.copy-error"; then
      # Teardown may unlink a task after the glob selected it but before cp opens
      # it. That task is no longer in the inventory; other copy failures remain
      # fatal rather than silently producing a partial snapshot.
      if [ ! -e "$meta" ]; then
        rm -f -- "$captured_meta" "$captured_meta.copy-error"
        continue
      fi
      cat "$captured_meta.copy-error" >&2
      snapshot_task_cleanup
      return 1
    fi
    rm -f -- "$captured_meta.copy-error"
    SNAPSHOT_TASK_METAS[SNAPSHOT_TASK_META_COUNT]=$captured_meta
    SNAPSHOT_TASK_KEYS[SNAPSHOT_TASK_META_COUNT]=$key
    SNAPSHOT_TASK_META_COUNT=$((SNAPSHOT_TASK_META_COUNT + 1))
  done
  while [ "$index" -lt "$SNAPSHOT_TASK_META_COUNT" ]; do
    meta=${SNAPSHOT_TASK_METAS[index]}
    id=${meta##*/}
    id=${id%.meta}
    prefetch_task_observations "$meta" "$id" "${SNAPSHOT_TASK_KEYS[index]}" &
    pids[active]=$!
    active=$((active + 1))
    index=$((index + 1))
    if [ "$active" -ge "$FM_SNAPSHOT_LOCAL_READ_CONCURRENCY" ]; then
      snapshot_wait_current_reads "${pids[@]}" || rc=1
      pids=()
      active=0
    fi
  done
  if [ "$active" -gt 0 ]; then
    snapshot_wait_current_reads "${pids[@]}" || rc=1
  fi
  if [ "$rc" -ne 0 ]; then
    snapshot_task_cleanup
    return 1
  fi
  snapshot_task_cache_prune
}

# Compose one task row from the observations its own worker captured.
task_json_row() {  # <captured-meta> <id>
  local meta=$1 id=$2 original_meta kind harness model effort mode yolo project worktree home projects spawn_gen backend target status_log report_path
  local remote_host remote_root current_file endpoint_file observation_line
  local pr pr_source current_json endpoint_exists agent_alive current_state current_source pr_from_status
  local open_decisions_tsv open_decisions_json open_decisions_found line
  local event_present event_raw event_verb event_note event_epoch event_age
  local meta_present report_present worktree_present home_present
  local branch remote_backend remote_target meta_backend terminal t3_thread_id window pr_head

    original_meta="$STATE/$id.meta"
    # One pass over the captured generation retains fm_meta_get's last-value
    # semantics without launching a subshell for every field.
    kind='' harness='' model='' effort='' mode='' yolo='' project='' worktree='' home='' projects=''
    spawn_gen='' branch='' remote_host='' remote_root='' remote_backend='' remote_target=''
    meta_backend='' terminal='' t3_thread_id='' window='' pr='' pr_head=''
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        kind=*) kind=${line#*=} ;;
        harness=*) harness=${line#*=} ;;
        model=*) model=${line#*=} ;;
        effort=*) effort=${line#*=} ;;
        mode=*) mode=${line#*=} ;;
        yolo=*) yolo=${line#*=} ;;
        project=*) project=${line#*=} ;;
        worktree=*) worktree=${line#*=} ;;
        home=*) home=${line#*=} ;;
        projects=*) projects=${line#*=} ;;
        spawn_gen=*) spawn_gen=${line#*=} ;;
        branch=*) branch=${line#*=} ;;
        remote_host=*) remote_host=${line#*=} ;;
        remote_root=*) remote_root=${line#*=} ;;
        remote_backend=*) remote_backend=${line#*=} ;;
        remote_target=*) remote_target=${line#*=} ;;
        backend=*) meta_backend=${line#*=} ;;
        terminal=*) terminal=${line#*=} ;;
        t3_thread_id=*) t3_thread_id=${line#*=} ;;
        window=*) window=${line#*=} ;;
        pr=*) pr=${line#*=} ;;
        pr_head=*) pr_head=${line#*=} ;;
      esac
    done < "$meta"
    kind=${kind:-ship}
    if [ -n "$remote_host" ]; then
      backend=${remote_backend:-unknown}
      target=$remote_target
    else
      backend=${meta_backend:-tmux}
      target=$window
      if [ "$backend" = orca ] && [ -n "$terminal" ]; then
        target=$terminal
      fi
      if [ "$backend" = t3code ] && [ -n "$t3_thread_id" ]; then
        target=$t3_thread_id
      fi
    fi
    status_log="$SNAPSHOT_TASK_DIR/$id.status"
    report_path="$SNAPSHOT_TASK_DIR/$id.report"
    # File-derived parts: from the row cache on a hit, else from the captured
    # status, and stored for the next run under the key read before capture.
    if [ "${SNAPSHOT_ROW_CACHE_HIT:-0}" = 1 ]; then
      event_present=$cached_event_present
      event_raw=$cached_event_raw
      event_verb=$cached_event_verb
      event_note=$cached_event_note
      event_epoch=$cached_event_epoch
      pr_from_status=$cached_pr_from_status
      open_decisions_found=$cached_open_decisions
    else
      pr_from_status=
      if [ -z "$pr" ]; then
        pr_from_status=$(first_pr_url_in_file "$status_log" || true)
      fi
      status_event_fields "$status_log"
      open_decisions_tsv=$(<"$SNAPSHOT_TASK_DIR/$id.open-decisions") || return 1
      open_decisions_found=$(printf '%s' "$open_decisions_tsv" | jq -c -R -s '
        [ splits("\n") | select(length > 0)
          | (capture("^(?<key>[^\t]*)\t(?<verb>[^\t]*)\t(?<summary>.*)$")?)
          | select(. != null) ]') || return 1
      snapshot_task_cache_write "$id" "${SNAPSHOT_ROW_CACHE_KEY:-}" "$event_present" "$event_raw" \
        "$event_verb" "$event_note" "$event_epoch" "$pr_from_status" "$open_decisions_found"
    fi
    status_event_age "$event_epoch"
    pr_source=meta
    if [ -z "$pr" ]; then
      pr=$pr_from_status
      pr_source=status_event
    fi
    if [ -z "$pr" ]; then
      pr_source=absent
    fi

    current_file="$SNAPSHOT_TASK_DIR/$id.json"
    current_json=$(<"$current_file") || return 1
    read -r current_state current_source < <(
      jq -r '[.state // "", .source // ""] | @tsv' "$current_file"
    )

    # Durable keyed open-decision set: fold the WHOLE status stream
    # (fm-classify-lib.sh's status_open_decisions) so a later unrelated event can
    # never mask a still-open captain decision. The set is derived purely from the
    # keyed fold - never from report bodies or decision-like prose - and then
    # reconciled against the crew LIFECYCLE, which only clears a stale decision the
    # crew has provably moved past. Two lifecycle signals clear it, neither of which
    # reads any report content:
    #   - a live activity read (run-step or busy pane) that is working/done, so a
    #     crew that resumed past a gate is not still reported as parked; and
    #   - a TERMINAL done/failed state on a single-owner task (scout or ship), whose
    #     deliverable is its report or PR, so a COMPLETED scout surfaces only as a
    #     report POINTER, never as a reopened pending decision.
    # Secondmates are excluded from lifecycle clearing: they are persistent and
    # multiplex many concerns onto one stream, so activity on one concern must
    # never clear another concern's keyed decision. A parked/blocked state, or a
    # non-authoritative status-log/none read on a still-live task, keeps the fold's
    # open decision surfacing.
    open_decisions_json=$open_decisions_found
    if [ "$kind" != secondmate ] && \
       { { { [ "$current_source" = run-step ] || [ "$current_source" = pane ]; } \
           && [ "$current_state" != parked ] && [ "$current_state" != blocked ]; } \
         || { [ "$current_state" = "done" ] || [ "$current_state" = "failed" ]; }; }; then
      open_decisions_json='[]'
    fi
    endpoint_exists=null
    agent_alive=not_checked
    endpoint_file="$SNAPSHOT_TASK_DIR/$id.endpoint"
    while IFS= read -r observation_line || [ -n "$observation_line" ]; do
      case "$observation_line" in
        endpoint_exists=*) endpoint_exists=${observation_line#*=} ;;
        agent_alive=*) agent_alive=${observation_line#*=} ;;
      esac
    done < "$endpoint_file" || return 1
    [ -f "$report_path" ] && report_present=true || report_present=false
    [ -e "$meta" ] && meta_present=true || meta_present=false
    [ -n "$worktree" ] && [ -e "$worktree" ] && worktree_present=true || worktree_present=false
    if [ -n "$home" ] && [ -n "$remote_host" ]; then
      home_present=null
    elif [ -n "$home" ] && [ -e "$home" ]; then
      home_present=true
    else
      home_present=false
    fi

    jq -n \
      --arg id "$id" \
      --arg kind "$kind" \
      --arg harness "$harness" \
      --arg model "$model" \
      --arg effort "$effort" \
      --arg mode "$mode" \
      --arg yolo "$yolo" \
      --arg branch "$branch" \
      --arg project "$project" \
      --arg worktree "$worktree" \
      --arg home "$home" \
      --arg projects "$projects" \
      --arg spawn_gen "$spawn_gen" \
      --arg backend "$backend" \
      --arg target "$target" \
      --arg remote_host "$remote_host" \
      --arg remote_root "$remote_root" \
      --arg pr "$pr" \
      --arg pr_source "$pr_source" \
      --arg pr_head "$pr_head" \
      --arg agent_alive "$agent_alive" \
      --arg observed_at "$SNAPSHOT_NOW" \
      --arg meta_path "$original_meta" \
      --arg status_path "$STATE/$id.status" \
      --arg event_raw "$event_raw" \
      --arg event_verb "$event_verb" \
      --arg event_note "$event_note" \
      --argjson event_age "$event_age" \
      --argjson event_present "$event_present" \
      --arg report_path "$DATA/$id/report.md" \
      --argjson meta_present "$meta_present" \
      --argjson worktree_present "$worktree_present" \
      --argjson home_present "$home_present" \
      --argjson current_state "$current_json" \
      --argjson endpoint_exists "$endpoint_exists" \
      --argjson open_decisions "$open_decisions_json" \
      --argjson report_present "$report_present" \
      '{
        id:$id,
        kind:$kind,
        harness:($harness // ""),
        model:($model | if . == "" then null else . end),
        effort:($effort | if . == "" then null else . end),
        mode:($mode // ""),
        yolo:($yolo // ""),
        branch:($branch | if . == "" then null else . end),
        project:($project // ""),
        spawn_gen:($spawn_gen | if . == "" then null else . end),
        backend:$backend,
        remote:(if $remote_host == "" then null else {host:$remote_host,root:$remote_root} end),
        paths:{
          meta:{path:$meta_path,present:$meta_present},
          status_log:{path:$status_path,present:$event_present,kind:"event_history",
            last_event:{state:$event_verb,note:$event_note,raw:$event_raw,age_seconds:$event_age}},
          worktree:{path:($worktree | if . == "" then null else . end),present:$worktree_present},
          home:{path:($home | if . == "" then null else . end),present:$home_present},
          report:{path:$report_path,present:$report_present}
        },
        secondmate_projects:($projects | if . == "" then [] else split(",") | map(gsub("^[[:space:]]+|[[:space:]]+$"; "")) | map(select(. != "")) end),
        current_state:($current_state + {observed_at:$observed_at,freshness:"fresh"}),
        endpoint:{target:($target | if . == "" then null else . end),exists:$endpoint_exists,agent_alive:$agent_alive,
          status:(if $endpoint_exists == false then "absent"
                  elif $agent_alive == "alive" or $agent_alive == "dead" then $agent_alive
                  else "unknown" end),
          observed_at:$observed_at,freshness:"fresh"},
        pr:{url:($pr | if . == "" then null else . end),source:$pr_source,head:($pr_head | if . == "" then null else . end)},
        hints:{
          pending_decision:any($open_decisions[]; .verb == "needs-decision"),
          blocked_event:any($open_decisions[]; .verb == "blocked"),
          open_decisions:$open_decisions,
          scout_report_present:$report_present,
          last_event_text:$event_raw
        },
        actions:(
          if $kind == "secondmate" then
            {send:"bin/fm-send.sh fm-\($id) \u0027<request>\u0027",
             watch:"read status/doc return channel; do not routinely fm-peek a secondmate for answers",
             return_channel_note:"Secondmate answers come back through status/doc paths after a marked fm-send request."}
          else
            {watch:"bin/fm-peek.sh fm-\($id)",
             steer:"bin/fm-send.sh fm-\($id) \u0027<instruction>\u0027",
             return_channel_note:null}
          end)
      }'
}

task_json_lines() {
  local index=0 id
  local -a row_files=()
  [ "$SNAPSHOT_TASK_META_COUNT" -gt 0 ] || { jq -n '[]'; return; }
  while [ "$index" -lt "$SNAPSHOT_TASK_META_COUNT" ]; do
    id=${SNAPSHOT_TASK_METAS[index]##*/}
    row_files[index]="$SNAPSHOT_TASK_DIR/${id%.meta}.row"
    index=$((index + 1))
  done
  jq -s 'sort_by(.id)' "${row_files[@]}"
}

# Main-home current-inventory validity: same orphan / unstructured-current checks
# used by secondmate_home_summary_json, without inventing live task rows.
# Meta inventory remains the sole source of live workers; this object only
# discloses backlog↔task inconsistency for renderers (Bearings omitted/gates).
main_inventory_json() {  # <backlog-json-file> <tasks-json-file>
  jq -n \
    --slurpfile backlog "$1" \
    --slurpfile tasks "$2" '
    ($backlog[0]) as $backlog
    | ($tasks[0]) as $tasks
    | ([ $backlog.records[]?
       | select((.state == "in_flight" or .state == "queued") and (.structured | not)) ]) as $unstructured_current
    | ([ $backlog.records[]?
         | select(.state == "in_flight" and .structured and .requires_child_metadata) ]) as $owned_in_flight
    | ([ $owned_in_flight[]
         | select(.id as $id | [$tasks[].id] | index($id) | not)
         | .id ]) as $orphan_in_flight
    | (($unstructured_current | length) == 0
       and ($orphan_in_flight | length) == 0) as $valid
    | (if ($unstructured_current | length) > 0 then "unstructured current backlog row"
       elif ($orphan_in_flight | length) > 0 then "in-flight backlog item has no child metadata"
       else null end) as $reason
    | {
        valid:$valid,
        reason:$reason,
        orphan_in_flight:$orphan_in_flight,
        unstructured_current_count:($unstructured_current | length)
      }'
}

# Project one home's canonical structured inventory into the bounded shape a
# validated parent read needs.
# This mode never reads parent events or terminal text and never aggregates
# nested secondmates.
secondmate_home_summary_json() {  # <backlog-json-file> <tasks-json-file>
  jq -n \
    --arg generated "$SNAPSHOT_NOW" \
    --argjson generated_epoch "$SNAPSHOT_EPOCH" \
    --arg home "$FM_HOME" \
    --argjson child_n "$FM_SNAPSHOT_SECONDMATE_CHILDREN" \
    --argjson queued_n "$FM_SNAPSHOT_SECONDMATE_QUEUED" \
    --argjson decisions_n "$FM_SNAPSHOT_SECONDMATE_DECISIONS" \
    --argjson landed_n "$FM_SNAPSHOT_SECONDMATE_LANDED_PER_HOME" \
    --slurpfile backlog "$1" \
    --slurpfile tasks "$2" --slurpfile contributions "$CONTRIBUTIONS_JSON_FILE" "$FM_LANDED_JQ_DEFS"'
    ($backlog[0]) as $backlog
    | ($tasks[0]) as $tasks
    | def trunc($n):
      tostring | gsub("\\s+"; " ")
      | if length > $n then .[:$n] + "…" else . end;
    def filed_epoch:
      (.since // null) as $filed
      | if ($filed | type) != "string" then null
        elif ($filed | test("T")) then try ($filed | fromdateiso8601) catch null
        else try (($filed + "T00:00:00Z") | fromdateiso8601) catch null end;
    def newest_filed_first:
      to_entries
      | sort_by((.value | filed_epoch) as $epoch
          | if $epoch == null then [1, 0, .key] else [0, -$epoch, .key] end)
      | map(.value);
    ([ $backlog.records[]?
       | select((.state == "in_flight" or .state == "queued") and (.structured | not)) ]) as $unstructured_current
    | ([ $backlog.records[]? | select(.state == "in_flight" and .structured) ]) as $owned_in_flight
    | ([ $backlog.records[]?
         | select(.structured and
             (.hold_bucket != null or .state == "queued" or
              (.state == "in_flight" and .current_role == "held"
               and (.id as $id
                    | any($tasks[]; .id == $id and .current_state.state == "working") | not)))) ]) as $queued_all
    | ([ $queued_all[]
         | select(.captain_actionable == true)
         | {id,key:.id,verb:"captain-hold",summary:(.title | trunc(160)),
            reason:(.hold_reason | trunc(160)),
             question:(.title + ": " + .hold_reason),
            hold_until:(.hold_until // null),
            hold_bucket:(.hold_bucket // null),
            hold_age_days:(.hold_age_days // null),source:"backlog"} ]) as $captain_holds_all
    | ([ $backlog.records[]? | select(landed_record)
         | {id:(.id | trunc(120)),title:(.title | trunc(120)),
            kind:((.kind // null) | if . == null then null else trunc(40) end),
            hold_kind:((.hold_kind // null) | if . == null then null else trunc(40) end),
            pr_url:((.pr_url // null) | if . == null then null else trunc(500) end),
            report_path:((.report_path // null) | if . == null then null else trunc(500) end),
            local_note:((.local_note // null) | if . == null then null else trunc(120) end),completion} ]
       | sort_by([(.completion.date // ""), .id]) | reverse) as $landed_all
    | ([ $tasks[] | select(.current_state.state == "unknown") ]) as $unknown_children
    | ([ $owned_in_flight[]
         | select(.requires_child_metadata)
         | select(.id as $id | [$tasks[].id] | index($id) | not) ]) as $orphan_in_flight
    | ([ $tasks[]
         | select(.kind != "secondmate")
         | select(.id as $id | [$owned_in_flight[].id] | index($id) | not)
         | {id,state:.current_state.state} ]) as $unowned_children
    | ([ $owned_in_flight[] as $work
         | $tasks[]
         | select(.kind != "secondmate")
         | select(.id == $work.id and (.current_state.state == "done" or .current_state.state == "failed"))
         | {id,state:.current_state.state} ]) as $terminal_in_flight
    | ([if $backlog.present != true then
          {kind:"missing_backlog",ids:[],reason:"missing structured backlog"}
        else empty end,
        if ($unstructured_current | length) > 0 then
          {kind:"unstructured_current",ids:[],reason:"unstructured current backlog row"}
        else empty end,
        if ($orphan_in_flight | length) > 0 then
          {kind:"orphan_in_flight",ids:($orphan_in_flight | map(.id)),
           reason:("in-flight backlog item has no child metadata: " + ($orphan_in_flight | map(.id) | join(", ")))}
        else empty end,
        if ($unowned_children | length) > 0 then
          {kind:"unowned_current",ids:($unowned_children | map(.id)),
           reason:("live child state has no in-flight backlog item: " +
                   ($unowned_children | map(.id + "=" + .state) | join(", ")))}
        else empty end,
        if ($terminal_in_flight | length) > 0 then
          {kind:"terminal_in_flight",ids:($terminal_in_flight | map(.id)),
           reason:("in-flight backlog item has terminal child state: " +
                   ($terminal_in_flight | map(.id + "=" + .state) | join(", ")))}
        else empty end]) as $strict_invalidities
    | ([ $owned_in_flight[] as $work
         | select($work.current_role != "program")
         | $tasks[]
         | select(.id == $work.id and .current_state.state == "working")
         | {id,kind,state:.current_state.state,
            model:(.model // null),effort:(.effort // null),
            repo:(($work.repo // .project // null) | if . == null then null else trunc(120) end),
            name:(($work.title // null) | if . == null then null else trunc(70) end),
            source:.current_state.source,
            doing:((.current_state.detail // "") | trunc(120))} ]) as $active_all
    | ($captain_holds_all
       + ([ $tasks[] as $t | ($t.hints.open_decisions // [])[]
            | {id:$t.id,key,verb,summary:(.summary | trunc(160)),reason:null,source:"status"} ])) as $decisions_all
    | ([ $queued_all[]
         | select((.unresolved_blocker_ids | length) > 0 or (.hold_reason != null and .hold_kind != null))
         | {id:(.id | trunc(120)),title:(.title | trunc(90)),
            blocked_by:((.unresolved_blocker_ids | join(",")) | if . == "" then null else trunc(120) end),
            blocked_by_ids:(.blocked_by_ids | map(trunc(120))),
            unresolved_blocker_ids:(.unresolved_blocker_ids | map(trunc(120))),
            reason:((.hold_reason // .blocked_reason // "blocked") | trunc(120)),source:"backlog"} ]
       + [ $owned_in_flight[] as $work
           | $tasks[]
           | select(.id == $work.id and (.current_state.state == "parked" or .current_state.state == "paused" or .current_state.state == "blocked"))
           | select(($work.hold_reason != null and $work.hold_kind != null) | not)
           | {id,title:((.backlog.title // .id) | trunc(90)),blocked_by:null,
              blocked_by_ids:[],unresolved_blocker_ids:[],
              reason:((.current_state.detail // .current_state.state) | trunc(120)),source:"child-state"} ]) as $holds_all
    | ($backlog.present == true
       and ($unstructured_current | length) == 0
       and ($unknown_children | length) == 0
       and ($orphan_in_flight | length) == 0
       and ($unowned_children | length) == 0
       and ($terminal_in_flight | length) == 0) as $valid
    | (if ($strict_invalidities | length) > 0 then $strict_invalidities[0].reason
       elif ($unknown_children | length) > 0 then
         "child current state unavailable: " + ($unknown_children | map(.id) | join(", "))
       else null end) as $reason
    | (if ($strict_invalidities | length) > 0 then $strict_invalidities[0] | del(.reason)
       elif ($unknown_children | length) > 0 then {kind:"child_current_unavailable",ids:($unknown_children | map(.id))}
       else {kind:null,ids:[]} end) as $invalidity
    | (if ($valid | not)
          and (($unknown_children | length) > 0
               or (["orphan_in_flight","unowned_current","terminal_in_flight"]
                   | index($invalidity.kind) | not))
       then "unknown"
       elif any($decisions_all[]; .verb == "needs-decision" or .verb == "captain-hold") then "captain_decision"
       elif ($active_all | length) > 0 then "active_child_work"
       elif ($holds_all | length) > 0 then "externally_held"
       else "no_active_work" end) as $state
    | {
        schema:"fm-secondmate-home-summary.v1",
        hold_classifier_schema:"fm-captain-hold-buckets.v1",
        contributions:$contributions[0],
        generated:$generated,
        generated_epoch:$generated_epoch,
        home:$home,
        valid:$valid,
        reason:$reason,
        invalidity:$invalidity,
        state:$state,
        active_children:$active_all[:$child_n],
        decisions_open:$decisions_all[:$decisions_n],
        holds:$holds_all[:$queued_n],
        queued:([$queued_all[] | {id:(.id | trunc(120)),title:(.title | tostring | gsub("\\s+"; " ")),
          question:(if .hold_kind == "captain" then (.title + ": " + .hold_reason) else null end),
          blocked_by:((.blocked_by // null) | if . == null then null else trunc(120) end),
          blocked_by_ids:((.blocked_by_ids // []) | map(trunc(120))),
          unresolved_blocker_ids:((.unresolved_blocker_ids // []) | map(trunc(120))),
          blocked_reason:((.blocked_reason // null) | if . == null then null else tostring | gsub("\\s+"; " ") end),
          hold_reason:((.hold_reason // null) | if . == null then null else tostring | gsub("\\s+"; " ") end),
          hold_kind:((.hold_kind // null) | if . == null then null else trunc(40) end),
          hold_until:((.hold_until // null) | if . == null then null else trunc(40) end),
          hold_bucket:(.hold_bucket // null),
          hold_age_days:(.hold_age_days // null),
          captain_actionable:(.captain_actionable // false),
          repo:((.repo // null) | if . == null then null else trunc(120) end),
          kind:((.kind // null) | if . == null then null else trunc(40) end),
          since:((.since // null) | if . == null then null else trunc(40) end)}]
          | ((map(select(.captain_actionable != true)) | newest_filed_first)
             + (map(select(.captain_actionable == true)) | newest_filed_first))
          | .[:$queued_n]),
        landed:(if $landed_n == 0 then $landed_all else $landed_all[:$landed_n] end),
        endpoints:([$tasks[] | {id,state:.current_state.state,source:.current_state.source,
          endpoint:(.endpoint + {target:((.endpoint.target // null) | if . == null then null else trunc(240) end)})}][:$child_n]),
        counts:{
          active_children:($active_all | length),
          decisions_open:($decisions_all | length),
          holds:($holds_all | length),
          queued:($queued_all | length),
          landed:($landed_all | length),
          endpoints:($tasks | length)
        },
        omitted:[
          (if ($active_all | length) > $child_n then {surface:"active_children",count:(($active_all | length) - $child_n)} else empty end),
          (if ($decisions_all | length) > $decisions_n then {surface:"decisions_open",count:(($decisions_all | length) - $decisions_n)} else empty end),
          (if ($queued_all | length) > $queued_n then {surface:"queued",count:(($queued_all | length) - $queued_n)} else empty end),
          (if ($tasks | length) > $child_n then {surface:"endpoints",count:(($tasks | length) - $child_n)} else empty end),
          (if $landed_n > 0 and ($landed_all | length) > $landed_n then {surface:"landed",count:(($landed_all | length) - $landed_n)} else empty end)
        ]
      }'
}

# Current registered-secondmate aggregation.
# The validated home summary is canonical.
# Parent status and bounded terminal capture remain untrusted supplemental evidence
# with explicit provenance, and can only produce a contradiction or unknown fallback.
FM_SNAPSHOT_SECONDMATE_LANDED_PER_HOME=${FM_SNAPSHOT_SECONDMATE_LANDED_PER_HOME:-10}
case "$FM_SNAPSHOT_SECONDMATE_LANDED_PER_HOME" in ''|*[!0-9]*) FM_SNAPSHOT_SECONDMATE_LANDED_PER_HOME=10 ;; esac

# GNU stat treats -f as a filesystem-report command, so a BSD-first fallback can
# pollute arithmetic input before failing. Select the platform syntax once.
if [ "$(uname 2>/dev/null || true)" = Darwin ]; then
  SNAPSHOT_STAT_STYLE=bsd
  file_mtime_epoch() { /usr/bin/stat -f '%m' "$1" 2>/dev/null || true; }
  file_mode_octal() { /usr/bin/stat -f '%Lp' "$1" 2>/dev/null || true; }
else
  SNAPSHOT_STAT_STYLE=gnu
  file_mtime_epoch() { stat -c '%Y' "$1" 2>/dev/null || true; }
  file_mode_octal() { stat -c '%a' "$1" 2>/dev/null || true; }
fi

registry_secondmates_json() {
  local reg="$DATA/secondmates.md" out rc reason mode script parse_filter output_filter
  if [ ! -f "$reg" ]; then
    jq -n --arg path "$reg" --arg observed "$SNAPSHOT_NOW" \
      '{present:false,available:true,complete:true,reason:null,provenance:"registered-table",path:$path,freshness:{status:"fresh",observed_at:$observed},records:[],input_truncated:false,records_truncated:false,reasons:[],lines_in_window:0,records_in_window:0}'
    return 0
  fi
  mode=$(file_mode_octal "$reg")
  if [ -z "$mode" ] || [ $((8#$mode & 0444)) -eq 0 ]; then
    jq -n --arg path "$reg" --arg observed "$SNAPSHOT_NOW" \
      --arg reason "registered secondmate table is unreadable" \
      '{present:true,available:false,complete:false,reason:$reason,provenance:"registered-table",path:$path,freshness:{status:"unavailable",observed_at:$observed},records:[],input_truncated:false,records_truncated:false,reasons:[$reason],lines_in_window:0,records_in_window:0}'
    return 0
  fi
  script=$(cat <<'BASH'
    f=$1
    max_lines=$2
    max_bytes=$3
    max_records=$4
    path=$5
    observed=$6
    parse_filter=$7
    output_filter=$8
    content=$(LC_ALL=C head -c "$((max_bytes + 1))" "$f" || exit 3; printf "\036") || exit 3
    content=${content%$'\036'}
    bytes=$(printf "%s" "$content" | LC_ALL=C wc -c | tr -d " ")
    byte_truncated=false
    if [ "$bytes" -gt "$max_bytes" ]; then
      byte_truncated=true
      content=$(printf "%s" "$content" | LC_ALL=C head -c "$max_bytes")
      complete=${content%$'\n'*}
      if [ "$complete" != "$content" ]; then
        content=$complete
      else
        content=
      fi
    fi
    if [ -n "$content" ]; then
      lines=$(printf "%s\n" "$content" | awk "END {print NR}")
    else
      lines=0
    fi
    line_truncated=false
    if [ "$lines" -gt "$max_lines" ]; then line_truncated=true; fi
    window=$(printf "%s\n" "$content" | LC_ALL=C head -n "$max_lines") || exit 3
    if [ -n "$window" ]; then
      lines_in_window=$(printf "%s\n" "$window" | awk "END {print NR}")
    else
      lines_in_window=0
    fi
    records=$(printf "%s\n" "$window" | jq -Rn "$parse_filter") || exit 3
    records_in_window=$(printf "%s" "$records" | jq "length") || exit 3
    records_truncated=false
    if [ "$records_in_window" -gt "$max_records" ]; then records_truncated=true; fi
    printf "%s" "$records" | jq \
      --arg path "$path" --arg observed "$observed" \
      --argjson byte_truncated "$byte_truncated" \
      --argjson line_truncated "$line_truncated" \
      --argjson records_truncated "$records_truncated" \
      --argjson lines_in_window "$lines_in_window" \
      --argjson records_in_window "$records_in_window" \
      --argjson max_records "$max_records" "$output_filter"
BASH
  )
  parse_filter=$(cat <<'JQ'
      [ inputs
        | select(startswith("- "))
        | (capture("^- (?<id>[^[:space:]]+)")?) as $id
        | select($id != null)
        | ([capture("^.*\\(host:[[:space:]]*(?<host>[^;)]*);[[:space:]]*root:[[:space:]]*(?<root>[^;)]*);[[:space:]]*home:[[:space:]]*(?<home>[^;)]*);[[:space:]]*scope:[[:space:]]*.*;[[:space:]]*projects:[[:space:]]*[^;)]*;[[:space:]]*added[[:space:]]+[0-9]{4}-[0-9]{2}-[0-9]{2}\\)[[:space:]]*$")?][0] // null) as $remote
        | ([capture("^.*\\(home:[[:space:]]*(?<home>[^;)]*);[[:space:]]*scope:[[:space:]]*.*;[[:space:]]*projects:[[:space:]]*[^;)]*;[[:space:]]*added[[:space:]]+[0-9]{4}-[0-9]{2}-[0-9]{2}\\)[[:space:]]*$")?][0] // null) as $local
        | ($local // $remote) as $route
        | (($local == null) and ($remote != null)) as $is_remote
        | {id:$id.id,home:($route.home // null),host:(if $is_remote then $remote.host else null end),root:(if $is_remote then $remote.root else null end),
           remote:$is_remote,registered:true,
           registry_error:(if $route == null or ($route.home | length) == 0 then "registry entry has no home" else null end)} ]
      | group_by(.id)
      | map(if length > 1 then .[0] + {registry_error:"duplicate secondmate id in registry"} else .[0] end)
JQ
  )
  output_filter=$(cat <<'JQ'
      {present:true,available:true,reason:null,provenance:"registered-table",path:$path,
       freshness:{status:"fresh",observed_at:$observed},
       records:(if length > $max_records then .[:$max_records] else . end),
       input_truncated:($byte_truncated or $line_truncated),records_truncated:$records_truncated,
       complete:(($byte_truncated or $line_truncated or $records_truncated) | not),
       reasons:[
         (if $byte_truncated then "byte_limit" else empty end),
         (if $line_truncated then "line_limit" else empty end),
         (if $records_truncated then "record_limit" else empty end)
       ],lines_in_window:$lines_in_window,records_in_window:$records_in_window}
JQ
  )
  out=$(fm_run_timed "$FM_SNAPSHOT_REGISTRY_TIMEOUT" bash -c "$script" \
    fm-secondmate-registry "$reg" "$FM_SNAPSHOT_REGISTRY_LINES" \
    "$FM_SNAPSHOT_REGISTRY_BYTES" "$FM_SNAPSHOT_REGISTRY_RECORDS" "$reg" "$SNAPSHOT_NOW" \
    "$parse_filter" "$output_filter" 2>/dev/null)
  rc=$?
  if [ "$rc" -eq 0 ] && printf '%s' "$out" | jq -e '
    .available == true and (.records | type) == "array"
  ' >/dev/null 2>&1; then
    printf '%s' "$out"
    return 0
  fi
  [ "$rc" -eq 124 ] && reason="registered secondmate table read timed out" \
    || reason="registered secondmate table is unreadable"
  jq -n --arg path "$reg" --arg observed "$SNAPSHOT_NOW" --arg reason "$reason" \
    '{present:true,available:false,complete:false,reason:$reason,provenance:"registered-table",path:$path,freshness:{status:"unavailable",observed_at:$observed},records:[],input_truncated:false,records_truncated:false,reasons:[$reason],lines_in_window:0,records_in_window:0}'
}

# The remote ledger collector is the one cross-home read path used by the
# default snapshot. It writes every remote result to a private file, launches
# all sampled homes together, and places the whole collector process group under
# fm-timeout-lib's single fleet-wide deadline. A timed-out child therefore cannot
# survive the snapshot and convoy a later read.
SNAPSHOT_COLLECT_DIR=
SNAPSHOT_SUMMARY_FILTER=
SNAPSHOT_CACHE_AVAILABLE=0
SNAPSHOT_COLLECTION_TIMED_OUT=0

summary_file_read() {  # <file> <expected-home> <output-file>
  local file=$1 home=$2 output=$3 captured bytes rc
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  captured=$(umask 077; mktemp "$SNAPSHOT_COLLECT_DIR/.selected-summary.XXXXXX") || return 1
  if ! LC_ALL=C head -c "$((FM_SNAPSHOT_SECONDMATE_MAX_BYTES + 1))" "$file" > "$captured"; then
    rm -f -- "$captured"
    return 1
  fi
  bytes=$(LC_ALL=C wc -c < "$captured" | tr -d ' ')
  case "$bytes" in
    ''|*[!0-9]*) rm -f -- "$captured"; return 1 ;;
  esac
  if [ "$bytes" -gt "$FM_SNAPSHOT_SECONDMATE_MAX_BYTES" ] \
    || ! jq -e -s --arg home "$home" -f "$SNAPSHOT_SUMMARY_FILTER" "$captured" >/dev/null 2>&1; then
    rm -f -- "$captured"
    return 1
  fi
  jq -c -s '.[0]' "$captured" > "$output"
  rc=$?
  rm -f -- "$captured"
  if [ "$rc" -ne 0 ]; then
    rm -f -- "$output"
    return "$rc"
  fi
  return 0
}


summary_file_oversized() {  # <file>
  local bytes
  [ -f "$1" ] && [ ! -L "$1" ] || return 1
  bytes=$(LC_ALL=C wc -c < "$1" | tr -d ' ')
  case "$bytes" in ''|*[!0-9]*) return 1 ;; esac
  [ "$bytes" -gt "$FM_SNAPSHOT_SECONDMATE_MAX_BYTES" ]
}

snapshot_cache_prepare() {
  local mode
  SNAPSHOT_CACHE_AVAILABLE=0
  if [ -e "$FM_SNAPSHOT_CACHE_DIR" ] || [ -L "$FM_SNAPSHOT_CACHE_DIR" ]; then
    [ -d "$FM_SNAPSHOT_CACHE_DIR" ] && [ ! -L "$FM_SNAPSHOT_CACHE_DIR" ] || return 1
    mode=$(file_mode_octal "$FM_SNAPSHOT_CACHE_DIR")
    case "$mode" in ''|*[!0-7]*) return 1 ;; esac
    [ $((8#$mode & 077)) -eq 0 ] || return 1
  else
    [ -d "$(dirname "$FM_SNAPSHOT_CACHE_DIR")" ] || return 1
    (umask 077; mkdir "$FM_SNAPSHOT_CACHE_DIR") 2>/dev/null || return 1
  fi
  SNAPSHOT_CACHE_AVAILABLE=1
}

snapshot_route_cache_path() {  # <id> <host> <home>
  local id=$1 host=$2 home=$3 key
  [ "$SNAPSHOT_CACHE_AVAILABLE" -eq 1 ] || return 1
  case "$id" in ''|.*|*[!A-Za-z0-9._-]*) return 1 ;; esac
  if command -v shasum >/dev/null 2>&1; then
    key=$(printf '%s\n%s\n%s\n' "$id" "$host" "$home" | shasum -a 256 | awk '{print $1}') || return 1
  elif command -v sha256sum >/dev/null 2>&1; then
    key=$(printf '%s\n%s\n%s\n' "$id" "$host" "$home" | sha256sum | awk '{print $1}') || return 1
  else
    return 1
  fi
  case "$key" in ''|*[!A-Fa-f0-9]*) return 1 ;; esac
  [ "${#key}" -eq 64 ] || return 1
  printf '%s/%s.json\n' "$FM_SNAPSHOT_CACHE_DIR" "$key"
}

snapshot_cache_store() {  # <summary-json-file> <destination>
  local summary_file=$1 destination=$2 tmp
  [ "$SNAPSHOT_CACHE_AVAILABLE" -eq 1 ] || return 1
  case "$destination" in "$FM_SNAPSHOT_CACHE_DIR"/*) ;; *) return 1 ;; esac
  [ ! -L "$destination" ] || return 1
  tmp=$(umask 077; mktemp "$FM_SNAPSHOT_CACHE_DIR/.summary.XXXXXX") || return 1
  if cp -- "$summary_file" "$tmp" && chmod 600 "$tmp" && mv -f -- "$tmp" "$destination"; then
    return 0
  fi
  rm -f -- "$tmp"
  return 1
}

prepare_remote_summary_collection() {  # <sampled-row-json-lines>
  local rows=$1 manifest collector row id home host cache_path remote_rows rc slot=0
  SNAPSHOT_COLLECT_DIR=$(umask 077; mktemp -d "${TMPDIR:-/tmp}/fm-fleet-ledgers.XXXXXX") || return 1
  SNAPSHOT_SUMMARY_FILTER="$SNAPSHOT_COLLECT_DIR/summary-filter.jq"
  cat > "$SNAPSHOT_SUMMARY_FILTER" <<'JQ'
length == 1 and (.[0] |
  .schema == "fm-secondmate-home-summary.v1"
  and .hold_classifier_schema == "fm-captain-hold-buckets.v1"
  and .home == $home
  and (.generated | type) == "string"
  and (.generated_epoch | type) == "number" and .generated_epoch >= 0 and (.generated_epoch | floor) == .generated_epoch
  and (.valid | type) == "boolean" and (.state | type) == "string"
  and (.invalidity | type) == "object" and (.invalidity.ids | type) == "array"
  and (.active_children | type) == "array" and (.decisions_open | type) == "array"
  and (.holds | type) == "array" and (.queued | type) == "array"
  and (.landed | type) == "array" and (.endpoints | type) == "array"
  and (.counts | type) == "object" and (.omitted | type) == "array"
)
JQ
  snapshot_cache_prepare || true
  manifest="$SNAPSHOT_COLLECT_DIR/manifest.jsonl"
  : > "$manifest"
  remote_rows=$(printf '%s\n' "$rows" | jq -c '
    select(.registered == true and .remote == true and (.registry_error // "") == "")
    | select((.id | type) == "string" and (.id | test("^[A-Za-z0-9][A-Za-z0-9._-]*$")))
    | select((.host | type) == "string" and (.host | length) > 0 and (.host | test("[[:cntrl:]]") | not))
    | select((.home | type) == "string" and (.home | startswith("/")) and (.home | test("[[:cntrl:]]") | not))') || return 1
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    id=$(printf '%s' "$row" | jq -r '.id')
    home=$(printf '%s' "$row" | jq -r '.home')
    host=$(printf '%s' "$row" | jq -r '.host')
    cache_path=$(snapshot_route_cache_path "$id" "$host" "$home" 2>/dev/null || true)
    slot=$((slot + 1))
    jq -cn --arg id "$id" --arg home "$home" --arg cache "$cache_path" --argjson slot "$slot" \
      '{id:$id,home:$home,cache:$cache,slot:$slot}' >> "$manifest" || return 1
  done <<EOF
$remote_rows
EOF
  [ -s "$manifest" ] || return 0

  collector="$SNAPSHOT_COLLECT_DIR/collect.sh"
  cat > "$collector" <<'BASH'
#!/usr/bin/env bash
set -u
script_dir=$1
manifest=$2
out_dir=$3
filter=$4
max_bytes=$5

valid_summary() {  # <file> <home>
  local file=$1 home=$2 bytes
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  bytes=$(LC_ALL=C wc -c < "$file" | tr -d ' ')
  case "$bytes" in ''|*[!0-9]*) return 1 ;; esac
  [ "$bytes" -le "$max_bytes" ] || return 1
  jq -e -s --arg home "$home" -f "$filter" "$file" >/dev/null 2>&1
}

bounded_collect() {  # <output> <error> <command...>
  local output=$1 error=$2 producer_rc bytes
  shift 2
  "$@" 2> "$error" | LC_ALL=C head -c "$((max_bytes + 1))" > "$output"
  producer_rc=${PIPESTATUS[0]}
  bytes=$(LC_ALL=C wc -c < "$output" | tr -d ' ')
  case "$bytes" in ''|*[!0-9]*) return 1 ;; esac
  [ "$bytes" -le "$max_bytes" ] || return 75
  return "$producer_rc"
}

collect_one() {  # <manifest-row>
  local row=$1 id home cache slot fetch status
  id=$(printf '%s' "$row" | jq -r '.id') || return
  home=$(printf '%s' "$row" | jq -r '.home') || return
  cache=$(printf '%s' "$row" | jq -r '.cache') || return
  slot=$(printf '%s' "$row" | jq -r '.slot') || return
  fetch="$out_dir/$slot.fetch"
  status="$out_dir/$slot.status"
  if bounded_collect "$fetch" "$out_dir/$slot.fetch.err" \
      "$script_dir/fm-on.sh" "$id" fm-remote-file.sh get state/home-summary.json "$max_bytes" \
      && valid_summary "$fetch" "$home"; then
    printf 'fresh\n' > "$status"
    return
  fi
  if [ -n "$cache" ] && valid_summary "$cache" "$home"; then
    printf 'cached\n' > "$status"
    return
  fi
  printf 'failed\n' > "$status"
}

while IFS= read -r row; do
  [ -n "$row" ] || continue
  collect_one "$row" &
done < "$manifest"
wait
BASH
  chmod 700 "$collector"
  SNAPSHOT_COLLECTION_TIMED_OUT=0
  if fm_run_timed "$FM_SNAPSHOT_BUDGET" bash "$collector" \
      "$SCRIPT_DIR" "$manifest" "$SNAPSHOT_COLLECT_DIR" "$SNAPSHOT_SUMMARY_FILTER" \
      "$FM_SNAPSHOT_SECONDMATE_MAX_BYTES"; then
    :
  else
    rc=$?
    [ "$rc" -eq 124 ] && SNAPSHOT_COLLECTION_TIMED_OUT=1
  fi
  return 0
}

snapshot_summary_age() {  # <summary-json-file>
  local generated age
  generated=$(jq -r '.generated_epoch' "$1" 2>/dev/null || true)
  case "$generated" in ''|*[!0-9]*) printf 'null\n'; return ;; esac
  age=$((SNAPSHOT_EPOCH - generated))
  [ "$age" -lt 0 ] && age=0
  printf '%s\n' "$age"
}

snapshot_collection_cleanup() {
  [ -z "$SNAPSHOT_COLLECT_DIR" ] || rm -rf -- "$SNAPSHOT_COLLECT_DIR"
  SNAPSHOT_COLLECT_DIR=
  SNAPSHOT_SUMMARY_FILTER=
}
snapshot_cleanup() {
  snapshot_task_cleanup
  snapshot_collection_cleanup
  cleanup_json_files
}
trap snapshot_cleanup EXIT

bounded_parent_activities_json() {  # <status-file>
  local f=$1 out rc reason script
  if [ ! -f "$f" ]; then
    jq -n '{records:[],available:true,input_truncated:false,retained_truncated:false,reasons:[],lines_in_window:0,records_in_window:0}'
    return 0
  fi
  script=$(cat <<'BASH'
    classify=$1
    f=$2
    max_lines=$3
    max_bytes=$4
    max_records=$5
    stat_style=$6
    . "$classify"
    if [ "$stat_style" = bsd ]; then
      size=$(/usr/bin/stat -f "%z" "$f" 2>/dev/null) || exit 3
    else
      size=$(stat -c "%s" "$f" 2>/dev/null) || exit 3
    fi
    content=$(LC_ALL=C tail -c "$max_bytes" "$f") || exit 3
    byte_truncated=false
    if [ "$size" -gt "$max_bytes" ]; then
      byte_truncated=true
      complete=${content#*$'\n'}
      if [ "$complete" != "$content" ]; then
        content=$complete
      else
        content=
      fi
    fi
    if [ -n "$content" ]; then
      lines_in_chunk=$(printf "%s\n" "$content" | awk "END {print NR}")
    else
      lines_in_chunk=0
    fi
    line_truncated=false
    if [ "$lines_in_chunk" -gt "$max_lines" ]; then line_truncated=true; fi
    window=$(printf "%s\n" "$content" | LC_ALL=C tail -n "$max_lines") || exit 3
    if [ -n "$window" ]; then
      lines_in_window=$(printf "%s\n" "$window" | awk "END {print NR}")
    else
      lines_in_window=0
    fi
    records=$(printf "%s\n" "$window" | status_open_activities - \
      | jq -R -s '[splits("\n") | select(length > 0)
          | (capture("^(?<key>[^\t]*)\t(?<verb>[^\t]*)\t(?<summary>.*)$")?)
          | select(. != null)]') || exit 3
    records_in_window=$(printf "%s" "$records" | jq "length") || exit 3
    retained_truncated=false
    if [ "$records_in_window" -gt "$max_records" ]; then retained_truncated=true; fi
    printf "%s" "$records" | jq \
      --argjson byte_truncated "$byte_truncated" \
      --argjson line_truncated "$line_truncated" \
      --argjson retained_truncated "$retained_truncated" \
      --argjson lines_in_window "$lines_in_window" \
      --argjson records_in_window "$records_in_window" \
      --argjson max_records "$max_records" '
        {records:(if length > $max_records then .[-$max_records:] else . end),
         available:true,
         input_truncated:($byte_truncated or $line_truncated),
         retained_truncated:$retained_truncated,
         reasons:[
           (if $byte_truncated then "byte_limit" else empty end),
           (if $line_truncated then "line_limit" else empty end),
           (if $retained_truncated then "activity_limit" else empty end)
         ],
         lines_in_window:$lines_in_window,
         records_in_window:$records_in_window}'
BASH
  )
  out=$(fm_run_timed "$FM_SNAPSHOT_PARENT_ACTIVITY_TIMEOUT" bash -c "$script" \
    fm-parent-activities "$SCRIPT_DIR/fm-classify-lib.sh" "$f" \
    "$FM_SNAPSHOT_PARENT_ACTIVITY_LINES" "$FM_SNAPSHOT_PARENT_ACTIVITY_BYTES" \
    "$FM_SNAPSHOT_PARENT_ACTIVITIES" "$SNAPSHOT_STAT_STYLE" 2>/dev/null)
  rc=$?
  if [ "$rc" -eq 0 ] && printf '%s' "$out" | jq -e '
    (.records | type) == "array" and (.available | type) == "boolean"
  ' >/dev/null 2>&1; then
    printf '%s' "$out"
    return 0
  fi
  [ "$rc" -eq 124 ] && reason="timeout" || reason="read_failed"
  jq -n --arg reason "$reason" \
    '{records:[],available:false,input_truncated:false,retained_truncated:false,reasons:[$reason],lines_in_window:0,records_in_window:0}'
}

terminal_evidence_json() {  # <parent-task-json> <event-note> <evidence-contradicts>
  local task=$1 note=$2 evidence_contradicts=$3 backend target exists expected out rc clean bytes lines seen=false contradiction=false reason='' remote_host id captured_meta
  backend=$(printf '%s' "$task" | jq -r '.backend // ""')
  target=$(printf '%s' "$task" | jq -r '.endpoint.target // ""')
  exists=$(printf '%s' "$task" | jq -r '.endpoint.exists // "unknown"')
  remote_host=$(printf '%s' "$task" | jq -r '.remote.host // ""')
  id=$(printf '%s' "$task" | jq -r '.id // ""')
  if [ -n "$remote_host" ]; then
    jq -n --arg observed "$SNAPSHOT_NOW" --arg reason "remote terminal evidence is not collected by the primary" \
      '{provenance:"remote-direct-report-terminal",trust:"untrusted-supplement",captured:false,observed_at:$observed,freshness:"not-collected",reason:$reason,lines:0,bytes:0,event_note_seen:false,contradiction:false}'
    return 0
  fi
  expected="fm-$id"
  if [ -z "$target" ] || [ "$exists" = false ]; then
    [ "$exists" = false ] && reason="recorded endpoint is absent" || reason="no recorded endpoint"
    jq -n --arg observed "$SNAPSHOT_NOW" --arg reason "$reason" \
      '{provenance:"parent-direct-report-terminal",trust:"untrusted-supplement",captured:false,observed_at:$observed,freshness:"unknown",reason:$reason,lines:0,bytes:0,event_note_seen:false,contradiction:false}'
    return 0
  fi
  captured_meta="$SNAPSHOT_TASK_DIR/$id.meta"
  if [ ! -f "$captured_meta" ] || ! snapshot_task_generation_is_current "$captured_meta" "$id"; then
    jq -n --arg observed "$SNAPSHOT_NOW" \
      '{provenance:"parent-direct-report-terminal",trust:"untrusted-supplement",captured:false,observed_at:$observed,freshness:"unknown",reason:"task generation changed during snapshot",lines:0,bytes:0,event_note_seen:false,contradiction:false}'
    return 0
  fi
  # shellcheck disable=SC2016 # Positional parameters expand inside the child bash, not here.
  out=$(fm_run_timed "$FM_SNAPSHOT_TERMINAL_TIMEOUT" bash -c \
    '. "$1"; fm_backend_capture "$2" "$3" "$4" "$5" | LC_ALL=C head -c "$6"; rc=${PIPESTATUS[0]}; [ "$rc" -eq 141 ] && rc=0; exit "$rc"' \
    fm-terminal-capture "$SCRIPT_DIR/fm-backend.sh" "$backend" "$target" "$FM_SNAPSHOT_TERMINAL_LINES" "$expected" "$FM_SNAPSHOT_TERMINAL_BYTES" 2>/dev/null)
  rc=$?
  if [ "$rc" -ne 0 ]; then
    [ "$rc" -eq 124 ] && reason="terminal capture timed out" || reason="terminal capture unavailable"
    jq -n --arg observed "$SNAPSHOT_NOW" --arg reason "$reason" \
      '{provenance:"parent-direct-report-terminal",trust:"untrusted-supplement",captured:false,observed_at:$observed,freshness:"unknown",reason:$reason,lines:0,bytes:0,event_note_seen:false,contradiction:false}'
    return 0
  fi
  if ! snapshot_task_generation_is_current "$captured_meta" "$id"; then
    jq -n --arg observed "$SNAPSHOT_NOW" \
      '{provenance:"parent-direct-report-terminal",trust:"untrusted-supplement",captured:false,observed_at:$observed,freshness:"unknown",reason:"task generation changed during snapshot",lines:0,bytes:0,event_note_seen:false,contradiction:false}'
    return 0
  fi
  clean=$(printf '%s' "$out" | tail -n "$FM_SNAPSHOT_TERMINAL_LINES" | LC_ALL=C head -c "$FM_SNAPSHOT_TERMINAL_BYTES")
  if command -v perl >/dev/null 2>&1; then
    clean=$(printf '%s' "$clean" | perl -pe 's/\e\[[0-?]*[ -\/]*[@-~]//g; s/[^\x09\x0A\x0D\x20-\x7E]//g')
  else
    clean=$(printf '%s' "$clean" | LC_ALL=C tr -cd '\11\12\15\40-\176')
  fi
  bytes=$(printf '%s' "$clean" | LC_ALL=C wc -c | tr -d ' ')
  if [ -n "$clean" ]; then
    lines=$(printf '%s\n' "$clean" | wc -l | tr -d ' ')
  else
    lines=0
  fi
  if [ -n "$note" ]; then
    case "$clean" in *"$note"*) seen=true ;; esac
  fi
  if [ "$seen" = true ] && [ "$evidence_contradicts" = true ]; then contradiction=true; fi
  jq -n \
    --arg observed "$SNAPSHOT_NOW" \
    --argjson lines "$lines" \
    --argjson bytes "$bytes" \
    --argjson seen "$seen" \
    --argjson contradiction "$contradiction" \
    '{provenance:"parent-direct-report-terminal",trust:"untrusted-supplement",captured:true,observed_at:$observed,freshness:"fresh",reason:null,lines:$lines,bytes:$bytes,event_note_seen:$seen,contradiction:$contradiction}'
}

parent_evidence_reconciliation_json() {  # <summary-json-file> <activities-json> <decisions-json>
  jq -n --slurpfile summary "$1" --argjson activities "$2" --argjson decisions "$3" '
    ($summary[0]) as $summary
    |
    def keyed: . != null and . != "" and . != "default";
    def result($e; $matches; $complete; $surface):
      $e + {
        verdict:(if ($e.key | keyed | not) then "inconclusive"
                 elif ($matches | length) > 0 then "corroborates"
                 elif $complete then "contradicts"
                 else "inconclusive" end),
        compared_to:$surface,
        matched:(if ($e.key | keyed) then ($matches[0] // null) else null end)
      };
    ([ $activities[] as $e
       | if $e.verb == "working" then
           ([ $summary.active_children[]
              | select(if ($e.key | keyed) then .id == $e.key else true end)
              | {surface:"active_children",id,key:null,verb:"working"}]) as $matches
           | result($e; $matches;
               $summary.counts.active_children == ($summary.active_children | length);
               "active_children")
         elif $e.verb == "paused" then
           ([ $summary.holds[]
              | select(if ($e.key | keyed) then .id == $e.key or .blocked_by == $e.key else true end)
              | {surface:"holds",id,key:(.blocked_by // null),verb:"paused"}]) as $matches
           | result($e; $matches;
               $summary.counts.holds == ($summary.holds | length);
               "holds")
         else
           $e + {verdict:"inconclusive",compared_to:null,matched:null}
         end ]) as $activity_results
    | ([ $decisions[] as $e
         | if $e.verb == "needs-decision" then
             ([ $summary.decisions_open[]
                | select(.verb == "needs-decision")
                | select(if ($e.key | keyed) then .key == $e.key else true end)
                | {surface:"decisions_open",id,key,verb}]) as $matches
             | result($e; $matches;
                 $summary.counts.decisions_open == ($summary.decisions_open | length);
                 "decisions_open")
           elif $e.verb == "blocked" then
             ([ $summary.decisions_open[]
                | select(.verb == "blocked")
                | select(if ($e.key | keyed) then .key == $e.key or .id == $e.key else true end)
                | {surface:"decisions_open",id,key,verb}]
              + [ $summary.holds[]
                  | select(if ($e.key | keyed) then .id == $e.key or .blocked_by == $e.key else true end)
                  | {surface:"holds",id,key:(.blocked_by // null),verb:"blocked"}]) as $matches
             | result($e; $matches;
                 ($summary.counts.decisions_open == ($summary.decisions_open | length)
                  and $summary.counts.holds == ($summary.holds | length));
                 "decisions_open_or_holds")
           else
             $e + {verdict:"inconclusive",compared_to:null,matched:null}
           end ]) as $decision_results
    | {provenance:"parent-status-keyed-fold",trust:"untrusted-supplement",
       activities:$activity_results,decisions:$decision_results,
       contradiction:any(($activity_results + $decision_results)[]; .verdict == "contradicts"),
       inconclusive:any(($activity_results + $decision_results)[]; .verdict == "inconclusive")}'
}

secondmate_current_json() {  # <parent-tasks-json-file> <output-file>
  local tasks_file=$1 output_file=$2 registry_file union_file records_file rows total_registered total shown truncated
  local row id home host remote registered registry_error task sampled_spawn_gen status_file status_observation_file event_raw event_note event_age observed_epoch observed_age
  local activity_scan activities decisions reconciliation provenance freshness reason summary_file summary_sampled summary_valid summary_invalidity state terminal terminal_contradiction contradiction
  local summary_source summary_age summary_observed summary_freshness cache_path collection_status collection_slot summary_index=0
  local seen_homes=''
  registry_file="$JSON_TRANSPORT_DIR/secondmate-registry.json"
  union_file="$JSON_TRANSPORT_DIR/secondmate-union.json"
  records_file="$JSON_TRANSPORT_DIR/secondmate-records.jsonl"
  registry_secondmates_json > "$registry_file" || return 1
  jq -n --slurpfile registry "$registry_file" --slurpfile tasks "$tasks_file" '
    ($registry[0]) as $registry
    |
    ($tasks[0]) as $tasks
    |
    ($registry.records // []) as $registered
    | (($registered | map(.id)) // []) as $registered_ids
    | ([ $registered[] as $r
         | $r + {parent_task:([$tasks[] | select(.id == $r.id)][0] // null)} ]
       + [ $tasks[] | select(.kind == "secondmate") as $t
           | select(($registered_ids | index($t.id)) == null)
           | {id:$t.id,home:($t.paths.home.path // null),
              registered:(if $registry.complete == true then false else null end),
              registry_error:(if $registry.complete == true
                              then "secondmate metadata is not registered"
                              else "secondmate registration is unknown because the registry read is incomplete or unavailable" end),
              parent_task:$t} ])
    | sort_by(.id)
    | {registry:$registry,records:.}' > "$union_file" || return 1
  total_registered=$(jq '[.records[] | select(.registered)] | length' "$union_file")
  total=$(jq '.records | length' "$union_file")
  rows=$(jq -c --argjson cap "$FM_SNAPSHOT_SECONDMATES" '(if $cap == 0 then .records else .records[:$cap] end)[]' "$union_file")
  shown=$(printf '%s\n' "$rows" | grep -c . || true)
  truncated=$((total - shown))
  : > "$records_file"
  if [ -n "$rows" ]; then
    prepare_remote_summary_collection "$rows" || return 1
  fi

  while IFS= read -r row; do
    [ -n "$row" ] || continue
    id=$(printf '%s' "$row" | jq -r '.id')
    home=$(printf '%s' "$row" | jq -r '.home // ""')
    host=$(printf '%s' "$row" | jq -r '.host // ""')
    remote=$(printf '%s' "$row" | jq -r '.remote // false')
    registered=$(printf '%s' "$row" | jq -r '.registered')
    registry_error=$(printf '%s' "$row" | jq -r '.registry_error // ""')
    task=$(printf '%s' "$row" | jq -c '.parent_task // {}')
    sampled_spawn_gen=$(printf '%s' "$task" | jq -r '.spawn_gen // ""')
    status_file=$(printf '%s' "$task" | jq -r '.paths.status_log.path // ""')
    status_observation_file=
    if [ -n "$status_file" ]; then status_observation_file="$SNAPSHOT_TASK_DIR/$id.status"; fi
    event_raw=$(printf '%s' "$task" | jq -r '.paths.status_log.last_event.raw // ""')
    event_note=$(printf '%s' "$task" | jq -r '.paths.status_log.last_event.note // ""')
    activity_scan=$(bounded_parent_activities_json "$status_observation_file")
    activities=$(printf '%s' "$activity_scan" | jq -c '.records')
    decisions=$(printf '%s' "$task" | jq -c '.hints.open_decisions // []')
    event_age=$(printf '%s' "$task" | jq -r '.paths.status_log.last_event.age_seconds // "null"')
    observed_epoch=$(file_mtime_epoch "$status_observation_file")
    observed_age=null
    if [ -n "$observed_epoch" ]; then
      observed_age=$((SNAPSHOT_EPOCH - observed_epoch))
      [ "$observed_age" -lt 0 ] && observed_age=0
    fi

    reason=$registry_error
    summary_index=$((summary_index + 1))
    summary_file="$SNAPSHOT_COLLECT_DIR/selected-summary-$summary_index.json"
    printf '{}\n' > "$summary_file" || return 1
    summary_sampled=false
    summary_valid=false
    if [ -z "$reason" ] && [ -z "$home" ]; then reason="no recorded secondmate home"; fi
    if [ -z "$reason" ]; then
      case "$home" in
        /*) : ;;
        *) reason="invalid home: registered path is not absolute" ;;
      esac
    fi
    if [ -z "$reason" ]; then
      if [ "$remote" = true ]; then
        [ -n "$host" ] || reason="invalid remote route: missing SSH host"
        case " $seen_homes " in
          *" $host:$home "*) reason="invalid home: duplicate resolved remote route" ;;
          *) seen_homes="$seen_homes $host:$home" ;;
        esac
      elif ! validate_secondmate_home "$id" "$home" 2>/dev/null; then
        reason="invalid home: $VALIDATION_ERROR"
      else
        home=$VALIDATED_HOME
        case " $seen_homes " in
          *" local:$home "*) reason="invalid home: duplicate resolved home route" ;;
          *) seen_homes="$seen_homes local:$home" ;;
        esac
      fi
    fi
    summary_source=
    summary_age=0
    summary_observed=$SNAPSHOT_NOW
    summary_freshness=fresh
    if [ -z "$reason" ]; then
      if [ "$remote" = true ]; then
        cache_path=$(snapshot_route_cache_path "$id" "$host" "$home" 2>/dev/null || true)
        collection_slot=$(jq -r --arg id "$id" 'select(.id == $id) | .slot' "$SNAPSHOT_COLLECT_DIR/manifest.jsonl" 2>/dev/null | head -1)
        collection_status=$(cat "$SNAPSHOT_COLLECT_DIR/$collection_slot.status" 2>/dev/null || true)
        if summary_file_read "$SNAPSHOT_COLLECT_DIR/$collection_slot.fetch" "$home" "$summary_file"; then
          summary_source='remote-ledger'
          [ -z "$cache_path" ] || snapshot_cache_store "$summary_file" "$cache_path" || true
        elif [ -n "$cache_path" ] && summary_file_read "$cache_path" "$home" "$summary_file"; then
          summary_source='remote-ledger-cache'
          summary_freshness=cached
        elif summary_file_oversized "$SNAPSHOT_COLLECT_DIR/$collection_slot.fetch"; then
          reason="structured home ledger exceeded byte limit and no valid cached copy is available"
        elif [ "$SNAPSHOT_COLLECTION_TIMED_OUT" -eq 1 ] && [ -z "$collection_status" ]; then
          reason="structured home ledger collection timed out and no valid cached copy is available"
        else
          reason="structured home ledger is missing, unreadable, or invalid and no valid cached copy is available"
        fi
      elif summary_file_read "$home/state/home-summary.json" "$home" "$summary_file"; then
        summary_source='local-ledger'
      elif summary_file_oversized "$home/state/home-summary.json"; then
        reason="structured home ledger exceeded byte limit"
      else
        reason="structured home ledger is missing, unreadable, or invalid"
      fi
      if [ -z "$reason" ]; then
        summary_age=$(snapshot_summary_age "$summary_file")
        summary_observed=$(jq -r '.generated' "$summary_file")
      fi
    fi
    if [ -z "$reason" ]; then
      summary_sampled=true
      summary_valid=$(jq -r '.valid' "$summary_file")
      if [ "$summary_valid" != true ]; then
        summary_invalidity=$(jq -r '.invalidity.kind // "unknown"' "$summary_file")
        case "$summary_invalidity" in
          child_current_unavailable|orphan_in_flight|unowned_current|terminal_in_flight) : ;;
          *) reason="structured home state invalid" ;;
        esac
      fi
    fi

    if [ -z "$reason" ]; then
      state=$(jq -r '.state' "$summary_file")
      reconciliation=$(parent_evidence_reconciliation_json "$summary_file" "$activities" "$decisions")
      contradiction=$(printf '%s' "$reconciliation" | jq -r '.contradiction')
      terminal_contradiction=$(printf '%s' "$reconciliation" | jq -r --arg note "$event_note" '
        any(.activities[]; .verdict == "contradicts" and .summary == $note)')
      if [ "$terminal_contradiction" = true ]; then
        terminal=$(terminal_evidence_json "$task" "$event_note" true)
      else
        terminal=$(jq -n --arg observed "$SNAPSHOT_NOW" \
          '{provenance:"parent-direct-report-terminal",trust:"untrusted-supplement",captured:false,observed_at:$observed,freshness:"not-collected",reason:"no useful contradiction check",lines:0,bytes:0,event_note_seen:false,contradiction:false}')
      fi
      if printf '%s' "$terminal" | jq -e '.contradiction == true' >/dev/null; then contradiction=true; fi
      jq -n \
        --arg id "$id" --arg home "$home" --arg host "$host" --argjson remote "$remote" --arg state "$state" --arg observed "$summary_observed" \
        --arg summary_source "$summary_source" --arg summary_freshness "$summary_freshness" --argjson summary_age "$summary_age" \
        --arg spawn_gen "$sampled_spawn_gen" \
        --argjson registered "$registered" --slurpfile summary "$summary_file" --argjson summary_valid "$summary_valid" --argjson decisions "$decisions" \
        --argjson activities "$activities" --argjson activity_scan "$activity_scan" \
        --argjson reconciliation "$reconciliation" --argjson terminal "$terminal" --argjson contradiction "$contradiction" \
        --arg event_raw "$event_raw" --arg event_note "$event_note" --argjson event_age "$event_age" '
        ($summary[0]) as $summary
        |
        {id:$id,home:$home,host:($host | if . == "" then null else . end),remote:$remote,registered:$registered,
         spawn_gen:($spawn_gen | if . == "" then null else . end),
         current:{state:$state,reason:(if $summary_valid then null else "structured home state invalid: " + ($summary.reason // "unknown reason") end)},invalidity:$summary.invalidity,
         reconcile_inventory:$summary.invalidity,
         provenance:{selected:"structured-home",structured_home:$home,summary_source:$summary_source,summary_valid:$summary_valid,
           trust:(if $summary_valid then "complete" else "partial-structured" end),parent_event_role:"historical-only"},
         freshness:{status:$summary_freshness,observed_at:$observed,age_seconds:$summary_age},
         active_children:$summary.active_children,
         decisions_open:$summary.decisions_open,holds:$summary.holds,queued:$summary.queued,
         contributions:($summary.contributions // null),
         landed:$summary.landed,endpoints:$summary.endpoints,counts:$summary.counts,omitted:$summary.omitted,
         parent_event:{raw:$event_raw,note:$event_note,age_seconds:$event_age,open_activities:$activities,open_decisions:$decisions,activity_scan:$activity_scan,reconciliation:$reconciliation},
         terminal_evidence:$terminal,contradiction:$contradiction}' >> "$records_file" || return 1
    else
      if [ -n "$event_raw" ]; then
        provenance='parent-event-fallback'
        freshness=historical-event
      else
        provenance=unknown
        freshness=unknown
      fi
      if [ -n "$event_raw" ]; then
        terminal=$(terminal_evidence_json "$task" "$event_note" false)
      else
        terminal=$(jq -n --arg observed "$SNAPSHOT_NOW" \
          '{provenance:"parent-direct-report-terminal",trust:"untrusted-supplement",captured:false,observed_at:$observed,freshness:"not-collected",reason:"no parent event to compare",lines:0,bytes:0,event_note_seen:false,contradiction:false}')
      fi
      jq -n \
        --arg id "$id" --arg home "$home" --arg host "$host" --argjson remote "$remote" --arg reason "$reason" --arg observed "$SNAPSHOT_NOW" \
        --arg spawn_gen "$sampled_spawn_gen" \
        --arg provenance "$provenance" --arg freshness "$freshness" --arg event_raw "$event_raw" --arg event_note "$event_note" \
        --argjson registered "$registered" --argjson event_age "$event_age" --argjson observed_age "$observed_age" --argjson activities "$activities" --argjson activity_scan "$activity_scan" \
        --argjson decisions "$decisions" --argjson terminal "$terminal" --slurpfile summary "$summary_file" --argjson summary_sampled "$summary_sampled" '
        ($summary[0]) as $summary
        |
        {id:$id,home:($home | if . == "" then null else . end),host:($host | if . == "" then null else . end),remote:$remote,registered:$registered,
         spawn_gen:($spawn_gen | if . == "" then null else . end),
         current:{state:"unknown",reason:(if $summary_sampled then "structured home state invalid: " + ($summary.reason // "unknown reason") else $reason end)},invalidity:null,
         reconcile_inventory:(if $summary_sampled then $summary.invalidity else null end),
         provenance:{selected:$provenance,structured_home:($home | if . == "" then null else . end),parent_event_role:"fallback-only-not-current"},
         freshness:{status:$freshness,observed_at:$observed,age_seconds:$observed_age},
         active_children:[],decisions_open:[],holds:[],queued:[],landed:[],endpoints:[],counts:{active_children:0,decisions_open:0,holds:0,queued:0,landed:0,endpoints:0},omitted:[],
         parent_event:{raw:$event_raw,note:$event_note,age_seconds:$event_age,open_activities:$activities,open_decisions:$decisions,activity_scan:$activity_scan},
         terminal_evidence:$terminal,contradiction:false}' >> "$records_file" || return 1
    fi
  done <<EOF
$rows
EOF
  snapshot_collection_cleanup
  jq -s \
    --slurpfile registry "$registry_file" \
    --argjson total_registered "$total_registered" \
    --argjson total "$total" \
    --argjson shown "$shown" \
    --argjson truncated "$truncated" \
    '{registry:$registry[0],records:.,total_registered:$total_registered,total:$total,shown:$shown,truncated:$truncated}' \
    "$records_file" > "$output_file"
}

secondmate_landed_from_current_json() {  # <secondmate-current-json-file> <output-file>
  jq -n --slurpfile current "$1" '
    ($current[0]) as $current
    |
    {records:[ $current.records[]
      | select(.provenance.selected == "structured-home") as $mate
      | $mate.landed[]
      | . + {home:$mate.home,home_id:$mate.id}],
     truncated:[ $current.records[]
       | select(.provenance.selected == "structured-home" and (.counts.landed > (.landed | length)))
       | .home],
     unreadable:[ $current.records[]
       | select(.current.state == "unknown" and .provenance.selected != "structured-home")
       | .home // ("<" + .id + ": unavailable>")],
     partial:[ $current.records[]
       | select(.provenance.selected == "structured-home" and .provenance.trust == "partial-structured")
       | .home // ("<" + .id + ": partial>")]}
    | .records |= sort_by([(.completion.date // ""), .id]) | .records |= reverse' > "$2"
}

# One jq pass over the whole listing: a home keeps hundreds of reports, so a
# process per report was most of an otherwise idle snapshot's process count.
# Each path is <data>/<id>/report.md, so the id is its second-to-last segment.
scout_report_lines() {
  if [ ! -d "$DATA" ]; then
    jq -n '[]'
    return 0
  fi
  LC_ALL=C find "$DATA" -mindepth 2 -maxdepth 2 -type f -name report.md -print \
    | jq -R -s '[ splits("\n") | select(length > 0) | {id:(split("/") | .[-2]),path:.} ] | sort_by(.id)'
}

BACKLOG_JSON=$(backlog_json) || { echo "fm-fleet-snapshot: backlog read failed" >&2; exit 1; }
contribution_tasks_json() {
  local meta id merge_authority
  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] && [ ! -L "$meta" ] || continue
    id=$(basename "$meta" .meta)
    merge_authority=unknown
    if fm_merge_authority_resolve "$FM_HOME" "$STATE" "$meta" "$id"; then
      merge_authority=$FM_MERGE_AUTHORITY
    fi
    jq -n --arg id "$id" --arg kind "$(meta_value "$meta" kind)" \
      --arg url "$(meta_value "$meta" pr)" --arg head "$(meta_value "$meta" pr_head)" \
      --arg merge_authority "$merge_authority" '{id:$id,kind:$kind,pr:{url:$url,head:$head},merge_authority:$merge_authority}'
  done | jq -s .
}

if [ "$OUTPUT_MODE" = contribution-input ]; then
  # Reuse the canonical backlog parser, without observing workers or other homes.
  # The backlog JSON can exceed Linux MAX_ARG_STRLEN (128 KiB) as one --argjson
  # argument, so both documents ride temp files via --slurpfile instead of argv.
  contribution_tasks=$(contribution_tasks_json) || { echo "fm-fleet-snapshot: contribution task read failed" >&2; exit 1; }
  contribution_input_dir=$(mktemp -d "${TMPDIR:-/tmp}/fm-fleet-snapshot.contrib.XXXXXX") || { echo "fm-fleet-snapshot: contribution temp dir failed" >&2; exit 1; }
  # shellcheck disable=SC2064  # The trap resolves this invocation's directory at exit.
  trap 'rm -rf -- "$contribution_input_dir"' EXIT
  printf '%s' "$BACKLOG_JSON" > "$contribution_input_dir/backlog.json" || { echo "fm-fleet-snapshot: contribution backlog write failed" >&2; exit 1; }
  printf '%s' "$contribution_tasks" > "$contribution_input_dir/tasks.json" || { echo "fm-fleet-snapshot: contribution tasks write failed" >&2; exit 1; }
  jq -n --slurpfile backlog "$contribution_input_dir/backlog.json" --slurpfile tasks "$contribution_input_dir/tasks.json" '{backlog:$backlog[0],tasks:$tasks[0]}' || { echo "fm-fleet-snapshot: contribution input assembly failed" >&2; exit 1; }
  exit 0
fi
prefetch_task_current_states || { echo "fm-fleet-snapshot: task observation failed" >&2; exit 1; }
TASKS_JSON=$(task_json_lines) || { echo "fm-fleet-snapshot: task snapshot failed" >&2; exit 1; }

JSON_TRANSPORT_DIR=$(mktemp -d "${TMPDIR:-/tmp}/fm-fleet-snapshot.XXXXXX") \
  || { echo "fm-fleet-snapshot: temporary transport directory creation failed" >&2; exit 1; }
BACKLOG_JSON_FILE="$JSON_TRANSPORT_DIR/backlog.json"
TASKS_JSON_FILE="$JSON_TRANSPORT_DIR/tasks.json"
MAIN_INVENTORY_JSON_FILE="$JSON_TRANSPORT_DIR/main-inventory.json"
SCOUT_REPORTS_JSON_FILE="$JSON_TRANSPORT_DIR/scout-reports.json"
SECONDMATE_CURRENT_JSON_FILE="$JSON_TRANSPORT_DIR/secondmate-current.json"
SECONDMATE_LANDED_JSON_FILE="$JSON_TRANSPORT_DIR/secondmate-landed.json"
printf '%s\n' "$BACKLOG_JSON" > "$BACKLOG_JSON_FILE" \
  || { echo "fm-fleet-snapshot: temporary backlog file write failed" >&2; exit 1; }
printf '%s\n' "$TASKS_JSON" > "$TASKS_JSON_FILE" \
  || { echo "fm-fleet-snapshot: temporary task file write failed" >&2; exit 1; }

CONTRIBUTIONS_JSON_FILE="$JSON_TRANSPORT_DIR/contributions.json"
CONTRIBUTION_TASKS_JSON=$(contribution_tasks_json) \
  || { echo "fm-fleet-snapshot: contribution task read failed" >&2; exit 1; }
printf '%s\n' "$CONTRIBUTION_TASKS_JSON" > "$JSON_TRANSPORT_DIR/contribution-tasks.json" \
  || { echo "fm-fleet-snapshot: contribution task staging failed" >&2; exit 1; }
jq -n --slurpfile backlog "$BACKLOG_JSON_FILE" --slurpfile tasks "$JSON_TRANSPORT_DIR/contribution-tasks.json" \
  '{backlog:$backlog[0],tasks:$tasks[0]}' > "$JSON_TRANSPORT_DIR/contribution-input.json"
FM_CONTRIBUTIONS_NOW="$SNAPSHOT_NOW" "$SCRIPT_DIR/fm-contributions.sh" snapshot \
  "$JSON_TRANSPORT_DIR/contribution-input.json" > "$CONTRIBUTIONS_JSON_FILE" \
  || { echo "fm-fleet-snapshot: contribution coverage unavailable" >&2; exit 1; }

if [ "$OUTPUT_MODE" = secondmate-home-summary ]; then
  secondmate_home_summary_json "$BACKLOG_JSON_FILE" "$TASKS_JSON_FILE" \
    || { echo "fm-fleet-snapshot: secondmate home summary failed" >&2; exit 1; }
  exit 0
fi

scout_report_lines > "$SCOUT_REPORTS_JSON_FILE" \
  || { echo "fm-fleet-snapshot: scout report snapshot failed" >&2; exit 1; }
main_inventory_json "$BACKLOG_JSON_FILE" "$TASKS_JSON_FILE" > "$MAIN_INVENTORY_JSON_FILE" \
  || { echo "fm-fleet-snapshot: main inventory summary failed" >&2; exit 1; }
secondmate_current_json "$TASKS_JSON_FILE" "$SECONDMATE_CURRENT_JSON_FILE" \
  || { echo "fm-fleet-snapshot: registered secondmate aggregation failed" >&2; exit 1; }
secondmate_landed_from_current_json "$SECONDMATE_CURRENT_JSON_FILE" "$SECONDMATE_LANDED_JSON_FILE" \
  || { echo "fm-fleet-snapshot: secondmate landed projection failed" >&2; exit 1; }

jq -n \
  --arg generated "$SNAPSHOT_NOW" \
  --arg fm_home "$FM_HOME" \
  --arg fm_root "$FM_ROOT" \
  --arg state "$STATE" \
  --arg data "$DATA" \
  --arg config "$CONFIG" \
  --arg projects "$PROJECTS" \
  --slurpfile backlog "$BACKLOG_JSON_FILE" \
  --slurpfile tasks "$TASKS_JSON_FILE" \
  --slurpfile main_inventory "$MAIN_INVENTORY_JSON_FILE" \
  --slurpfile contributions "$CONTRIBUTIONS_JSON_FILE" \
  --slurpfile scout_reports "$SCOUT_REPORTS_JSON_FILE" \
  --slurpfile secondmate_current "$SECONDMATE_CURRENT_JSON_FILE" \
  --slurpfile secondmate_landed "$SECONDMATE_LANDED_JSON_FILE" \
  '($backlog[0]) as $backlog
   | ($tasks[0]) as $tasks
   | ($main_inventory[0]) as $main_inventory
   | ($scout_reports[0]) as $scout_reports
   | ($secondmate_current[0]) as $secondmate_current
   | ($secondmate_landed[0]) as $secondmate_landed
   | def backlog_by_id($id): ($backlog.records[]? | select(.structured == true and .id == $id) | .) // null;
   def task_by_id($id): ($tasks[]? | select(.id == $id) | .) // null;
   def report_kind($id): (task_by_id($id).kind // backlog_by_id($id).kind // "scout");
   {
     schema:"fm-fleet-snapshot.v1",
     generated:$generated,
     fm_home:$fm_home,
     roots:{fm_root:$fm_root,state:$state,data:$data,config:$config,projects:$projects},
     backlog:$backlog,
     tasks:($tasks | map(. + {backlog:backlog_by_id(.id)})),
     main_inventory:$main_inventory,
     contributions:$contributions[0],
     scout_reports:($scout_reports | map(. + {kind:report_kind(.id)})),
     secondmate_current:$secondmate_current,
     secondmate_landed:$secondmate_landed,
     secondmate_guidance:{
       note:"For kind=secondmate, bearings selects validated structured state from that registered home; parent events and bounded terminal evidence are fallback-only supplements and never current-state authority."
     }
   }'
