#!/usr/bin/env bash
# Perform the approved local merge for a local-only ship task: fast-forward the
# project's landing branch to local_done_head= in state/<task-id>.meta,
# recorded when the done report was accepted by bin/fm-dod-lib.sh. Missing or
# malformed heads refuse. Legacy tasks with no head must report readiness again
# before approval. The recorded ship branch must still point at that exact commit.
# The landing branch is the task's recorded base_branch= (bin/fm-spawn.sh writes
# it from --base-branch) when there is one, read from the task record and never
# from the clone's origin/HEAD record, so a task based on a named feature or
# release branch lands on that branch without anyone re-pointing the clone's
# default-branch record by hand; a task with no recorded base lands on the
# default branch exactly as before. The project's main checkout must be on that
# landing branch and clean; a checkout on any other branch, including the
# default branch when the task recorded a base, is refused by name rather than
# landed somewhere else.
#
# This is firstmate's merge gate-action (the captain's merge authority applied
# locally instead of via a GitHub PR). It is the one sanctioned exception to hard
# rule #1 "never run state-changing git in projects/", and it is narrow: it only
# runs for mode=local-only tasks, only after the captain approves (or yolo=on
# auto-approves), and only as a clean fast-forward. A diverged branch needs a
# rebase and a new task/approval record under bin/fm-dod-lib.sh's head-latching
# contract before landing. See AGENTS.md prime directives,
# project management, and task lifecycle.
# The task's existing per-task control lock serializes the captain-hold check
# through that fast-forward. A still-held or unreadable row refuses before the
# merge, so a captain approval must be recorded as an `answer --release` before
# this entrypoint is invoked. The lock ends when the fast-forward returns, or
# when a delegated landing has published its receipt;
# docs/captain-hold-lifecycle.md owns the accepted merge-to-cleanup residual.
# A per-checkout lock in the project's Git directory serializes different
# tasks across the checks, checkout update, ref transaction, and rollback.
# tests/fm-merge-local.test.sh covers pinned-head landing and race refusals.
#
# Usage:
#   fm-merge-local.sh <task-id>
#       Land this home's own local-only ship task from its fm/<task-id> branch.
#
#   fm-merge-local.sh <landing-id> --offer <offer-file> --expect-head <sha>
#       Land the pinned offer a local-only secondmate child published for one of
#       its tasks. This is the same guard, not a second landing system: the
#       authority is still a captain-held backlog row, here the row named by
#       <landing-id>, whose parent-owned landing record must already pin this
#       exact offer through bin/fm-local-handoff.sh request, and the pinned
#       <sha> is the exact head that approval named. No worker record is read, written, or invented for the
#       child; its identity comes from its own offer, re-proved against both
#       homes' live records under this home's lock. The offered commit arrives
#       through the offer's git bundle into a private import ref - never a
#       remote, a forge, or shared object storage - and the fast-forward is
#       followed by a durable landing receipt in the child home, which is the
#       only thing that later permits that child task's ordinary teardown, and
#       only then by closing the landing row <landing-id>.
#       A landing whose receipt cannot be published reports the work as landed
#       but unacknowledged and names the idempotent recovery command; it never
#       reports success.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
PROJECTS="${FM_PROJECTS_OVERRIDE:-$FM_HOME/projects}"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-tasks-axi-lib.sh
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-local-handoff-lib.sh
. "$SCRIPT_DIR/fm-local-handoff-lib.sh"
# shellcheck source=bin/fm-dod-lib.sh
. "$SCRIPT_DIR/fm-dod-lib.sh"
if [ "$#" -lt 1 ] || ! fm_pr_task_id_valid "$1"; then
  echo "error: invalid local merge request" >&2
  exit 2
fi
ID=$1
shift
OFFER_FILE=
EXPECT_HEAD=
while [ "$#" -gt 0 ]; do
  case "$1" in
    --offer)
      [ "$#" -ge 2 ] || { echo "error: --offer needs the child's offer file" >&2; exit 2; }
      OFFER_FILE=$2
      shift 2
      ;;
    --expect-head)
      [ "$#" -ge 2 ] || { echo "error: --expect-head needs the approved commit" >&2; exit 2; }
      EXPECT_HEAD=$2
      shift 2
      ;;
    *)
      echo "error: unknown local merge option $1" >&2
      exit 2
      ;;
  esac
done
DELEGATED=0
if [ -n "$OFFER_FILE" ] || [ -n "$EXPECT_HEAD" ]; then
  DELEGATED=1
  if [ -z "$OFFER_FILE" ] || [ -z "$EXPECT_HEAD" ]; then
    echo "error: a delegated landing needs both --offer and --expect-head, because the approval is pinned to one exact commit" >&2
    exit 2
  fi
fi
fm_backlog_directory_present "$STATE" "state directory" || {
  echo "error: local merge refused: $FM_BACKLOG_TRANSITION_ERROR" >&2
  exit 1
}
META="$STATE/$ID.meta"

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
"$FM_ROOT/bin/fm-guard.sh" || true
# Role partition: landing local-only work is MAIN-owned; the Pi supervision
# branch reports readiness and never lands (contract: bin/fm-lease-lib.sh;
# no-op in homes without a branch actor). This action is deliberately NOT
# relocated under the away-posture record: unlike the PR merge it has no
# record-side grant gate of its own, so a parked main keeps it held for the
# captain's return. This precedes reading the task record, because the wrong
# actor is refused for its role whatever it says.
# shellcheck source=bin/fm-lease-lib.sh
. "$SCRIPT_DIR/fm-lease-lib.sh"
fm_lease_forbid_branch "local-only landing (fm-merge-local)"

PARENT_HOME=$(cd "$FM_HOME" && pwd -P)
MERGE_EXPECTED_SPAWN_GEN=
MERGE_EXPECTED_HEAD=
if [ "$DELEGATED" -eq 1 ]; then
  # A delegated landing has no worker of its own and never fabricates one. Its
  # authority is the parent-owned backlog row $ID that the captain-hold check
  # below reads; the child's incarnation is carried by the offer and re-proved
  # against the child's own record.
  if [ -e "$META" ]; then
    echo "error: $ID has a worker record at $META; a delegated landing takes the parent-owned landing record id, not a task id" >&2
    exit 1
  fi
else
  [ -f "$META" ] || { echo "error: no meta for task $ID at $META" >&2; exit 1; }
  if ! fm_backlog_meta_spawn_gen_optional "$META" "$STATE"; then
    echo "error: local merge refused: $FM_BACKLOG_TRANSITION_ERROR" >&2
    exit 1
  fi
  MERGE_EXPECTED_SPAWN_GEN=$FM_BACKLOG_META_SPAWN_GEN
  PROJ=$(grep '^project=' "$META" | cut -d= -f2-)
  MODE=$(grep '^mode=' "$META" | cut -d= -f2- || true)
  [ "$MODE" = local-only ] || { echo "error: task $ID is mode=$MODE, not local-only; merge GitHub PR tasks with bin/fm-pr-review.sh merge <id> <PR url> when the review policy requires the reviewed-head handoff and bin/fm-pr-merge.sh <id> <PR url> otherwise, or GitLab MR tasks with bin/fm-pr-merge.sh <id> <MR url>, after approval" >&2; exit 1; }
  PROJECT_NAME=$(basename "$PROJ")
  # A bound local-only clone is a CHILD copy of someone else's project. Landing
  # it here would produce a merge no receipt can ever prove, and teardown would
  # then have nothing durable to check, so this refuses and names the path that
  # does work. It precedes the done-head read, because no record makes a
  # bound copy landable.
  if fm_local_handoff_binding_present "$PARENT_HOME" "$PROJECT_NAME"; then
    echo "error: project $PROJECT_NAME in this home is a bound local-only clone; publish the work with bin/fm-local-handoff.sh offer $ID and have the parent land it" >&2
    exit 1
  fi
  MERGE_EXPECTED_HEAD=$(fm_dod_local_done_head "$META") || {
    echo "error: missing or malformed local done head for task $ID; report readiness before approval" >&2
    exit 1
  }
fi

MERGE_CONTROL_LOCK=
MERGE_META_LOCK=
MERGE_PROJECT_LOCK=
IMPORT_REF=
merge_control_cleanup() {
  [ -z "$IMPORT_REF" ] || git -C "$PROJ" update-ref -d "$IMPORT_REF" >/dev/null 2>&1 || true
  [ -z "$MERGE_PROJECT_LOCK" ] || fm_lock_release "$MERGE_PROJECT_LOCK" || true
  [ -z "$MERGE_META_LOCK" ] || fm_lock_release "$MERGE_META_LOCK" || true
  [ -z "$MERGE_CONTROL_LOCK" ] || fm_lock_release "$MERGE_CONTROL_LOCK" || true
}
trap merge_control_cleanup EXIT
MERGE_CONTROL_LOCK="$STATE/.control-$ID.lock"
fm_lock_acquire_wait "$MERGE_CONTROL_LOCK"
if [ "$DELEGATED" -eq 0 ]; then
  MERGE_META_LOCK=$(fm_meta_lock_path "$META")
  fm_lock_acquire_wait "$MERGE_META_LOCK"
  if ! fm_backlog_meta_spawn_gen_optional "$META" "$STATE"; then
    echo "error: task $ID changed while waiting to merge; refusing: $FM_BACKLOG_TRANSITION_ERROR" >&2
    exit 1
  fi
  if [ "$FM_BACKLOG_META_SPAWN_GEN" != "$MERGE_EXPECTED_SPAWN_GEN" ]; then
    echo "error: task $ID changed incarnation while waiting to merge; refusing" >&2
    exit 1
  fi
  MERGE_HEAD=$(fm_dod_local_done_head "$META") || {
    echo "error: missing or malformed local done head for task $ID" >&2
    exit 1
  }
  [ "$MERGE_HEAD" = "$MERGE_EXPECTED_HEAD" ] || {
    echo "error: task $ID local done head changed while waiting to merge; refusing" >&2
    exit 1
  }
fi

OFFER_BLOB=
LANDING_BLOB=
# A delegated landing records no base branch of its own, so it lands on the
# default branch; a task of this home reads its recorded base below.
BASE_BRANCH=
if [ "$DELEGATED" -eq 1 ]; then
  [ -d "$PROJECTS" ] || { echo "error: projects directory $PROJECTS is not present" >&2; exit 1; }
  PROJECTS_ABS=$(cd "$PROJECTS" && pwd -P)
  fm_local_handoff_valid_sha "$EXPECT_HEAD" || { echo "error: --expect-head must be a full commit id" >&2; exit 1; }
  fm_local_handoff_offer_load "$OFFER_FILE" || { echo "error: $FM_LOCAL_HANDOFF_ERROR" >&2; exit 1; }
  OFFER_BLOB=$FM_LOCAL_HANDOFF_RECORD
  OFFER_HEAD=$(fm_local_handoff_field "$OFFER_BLOB" head)
  if [ "$OFFER_HEAD" != "$EXPECT_HEAD" ]; then
    echo "error: the offer at $OFFER_FILE is at $OFFER_HEAD, not the approved $EXPECT_HEAD; a moved head needs its own approval" >&2
    exit 1
  fi
  # Re-proved here, under the lock, rather than at approval time: a re-seeded
  # binding, a re-registered route, a respawned child task or a moved branch
  # between approval and landing must refuse, not land.
  if ! fm_local_handoff_offer_identity_proves "$OFFER_BLOB" "$PARENT_HOME" "$DATA" "$PROJECTS_ABS"; then
    echo "error: $FM_LOCAL_HANDOFF_ERROR" >&2
    exit 1
  fi
  PROJECT_NAME=$(fm_local_handoff_field "$OFFER_BLOB" project)
  PROJ="$PROJECTS_ABS/$PROJECT_NAME"
  CHILD_TASK=$(fm_local_handoff_field "$OFFER_BLOB" task)
  # Custody does not chain: a home whose own clone is a bound child copy is not
  # the primary for anything, so it may not accept a delegated landing either.
  if fm_local_handoff_binding_present "$PARENT_HOME" "$PROJECT_NAME"; then
    echo "error: this home's clone of $PROJECT_NAME is itself a bound local-only copy; only the home that seeded it lands its work" >&2
    exit 1
  fi
  # The project's registered delivery posture is re-read here rather than
  # trusted from seed time: a project moved off local-only is landed through
  # its forge path, and a bundle import into it would be a route change the
  # captain never approved.
  if ! fm_local_handoff_project_still_local_only "$SCRIPT_DIR" "$FM_HOME" "$DATA" "$PROJECT_NAME"; then
    echo "error: $FM_LOCAL_HANDOFF_ERROR" >&2
    exit 1
  fi
  # The approval itself is the captain-held row $ID checked below. This is the
  # parent-owned record that binds that one pending call to this exact offer,
  # written by bin/fm-local-handoff.sh request while the row was still held, so
  # a release recorded for one head can never be inherited by a later one.
  if ! fm_local_handoff_landing_load "$DATA" "$ID"; then
    echo "error: $FM_LOCAL_HANDOFF_ERROR" >&2
    echo "Pin the approved offer with bin/fm-local-handoff.sh request $ID --offer $OFFER_FILE while the row is still held." >&2
    exit 1
  fi
  LANDING_BLOB=$FM_LOCAL_HANDOFF_RECORD
  if [ "$(fm_local_handoff_field "$LANDING_BLOB" state)" = landed ]; then
    echo "error: landing record $ID already recorded $(fm_local_handoff_field "$LANDING_BLOB" head) as landed; further work needs its own held row and its own pinned offer" >&2
    exit 1
  fi
  if ! fm_local_handoff_landing_matches_offer "$LANDING_BLOB" "$OFFER_BLOB" "$PARENT_HOME" "$PROJ"; then
    echo "error: $FM_LOCAL_HANDOFF_ERROR" >&2
    exit 1
  fi
fi

if [ "$DELEGATED" -eq 1 ]; then
  # Import the offered commit from the offer's own bundle. A bundle is a file,
  # so this adds no remote, contacts no forge, and shares no object storage; a
  # stale import ref from an earlier attempt is dropped first so nothing is
  # forced and the fetched result can be compared against the pinned head.
  IMPORT_REF="refs/fm-local-handoff/$(fm_local_handoff_field "$OFFER_BLOB" secondmate)/$CHILD_TASK"
  git -C "$PROJ" update-ref -d "$IMPORT_REF" >/dev/null 2>&1 || true
  if ! git -C "$PROJ" fetch --no-tags --quiet \
    "$(fm_local_handoff_field "$OFFER_BLOB" bundle)" \
    "refs/heads/$(fm_local_handoff_field "$OFFER_BLOB" branch):$IMPORT_REF"; then
    echo "error: could not import the offered commit from the offer's bundle into $PROJ" >&2
    exit 1
  fi
  IMPORTED=$(git -C "$PROJ" rev-parse --verify --quiet "$IMPORT_REF" 2>/dev/null || true)
  if [ "$IMPORTED" != "$EXPECT_HEAD" ]; then
    echo "error: the imported bundle left ${IMPORTED:-no commit} in $PROJ, not the approved $EXPECT_HEAD" >&2
    exit 1
  fi
  BRANCH=$(fm_local_handoff_field "$OFFER_BLOB" branch)
  MERGE_HEAD=$EXPECT_HEAD
  MERGE_REF=$IMPORT_REF
else
  BASE_BRANCH=$(grep '^base_branch=' "$META" | cut -d= -f2- || true)
  BRANCH=$(grep '^branch=' "$META" | cut -d= -f2- || true)
  [ -n "$BRANCH" ] || BRANCH="fm/$ID"
  if ! git check-ref-format --branch "$BRANCH" >/dev/null 2>&1; then
    echo "error: task $ID has an invalid recorded ship branch '$BRANCH'" >&2
    exit 1
  fi
  git -C "$PROJ" rev-parse --verify --quiet "refs/heads/$BRANCH" >/dev/null || { echo "error: branch $BRANCH does not exist in $PROJ" >&2; exit 1; }
  MERGE_REF="refs/heads/$BRANCH"
fi

# The ref the landing fast-forwards to must still name the approved commit: the
# task's recorded ship branch, or a delegated landing's private import ref.
local_head_matches() {
  [ "$(git -C "$PROJ" rev-parse --verify --quiet "$MERGE_REF^{commit}")" = "$MERGE_HEAD" ]
}
project_git_dir=$(git -C "$PROJ" rev-parse --absolute-git-dir) || {
  echo "error: cannot determine the project checkout's Git directory" >&2
  exit 1
}
MERGE_PROJECT_LOCK="$project_git_dir/fm-local-landing.lock"
fm_lock_acquire_wait "$MERGE_PROJECT_LOCK"
local_head_matches || { echo "error: branch $BRANCH differs from the recorded local done head; refusing" >&2; exit 1; }

# The landing branch: the task's recorded base when it has one, else the
# project's default branch. A recorded base is read from the task record only.
if [ -n "$BASE_BRANCH" ]; then
  fm_base_branch_valid "$BASE_BRANCH" local-only none "fm-merge-local.sh $ID" || exit 1
  git -C "$PROJ" rev-parse --verify --quiet "refs/heads/$BASE_BRANCH" >/dev/null || {
    echo "error: task $ID lands on its recorded base branch '$BASE_BRANCH', but $PROJ has no local branch of that name; create or check it out there, then retry" >&2
    exit 1
  }
  DEFAULT=$BASE_BRANCH
else
  DEFAULT=$(fm_local_handoff_default_branch "$PROJ") || { echo "error: cannot determine default branch for $PROJ; expected origin/HEAD, main, or master" >&2; exit 1; }
fi

# The project's main checkout must be on the landing branch and clean, so the
# fast-forward lands predictably (firstmate never writes here otherwise).
cur=$(git -C "$PROJ" symbolic-ref HEAD 2>/dev/null || echo "")
cur=${cur#refs/heads/}
if [ "$cur" != "$DEFAULT" ]; then
  if [ -n "$BASE_BRANCH" ]; then
    echo "error: $PROJ is on '$cur', but task $ID lands on its recorded base branch '$BASE_BRANCH'; check out $BASE_BRANCH in $PROJ before retrying, because the base named at intake is the landing branch and is not re-pointed here" >&2
  else
    echo "error: $PROJ is on '$cur', expected default branch '$DEFAULT'; cannot merge safely" >&2
  fi
  exit 1
fi
if [ -n "$(git -C "$PROJ" status --porcelain 2>/dev/null | head -1)" ]; then
  echo "error: $PROJ has a dirty working tree; refusing to merge into it" >&2
  exit 1
fi

# Clean fast-forward only: DEFAULT must be an ancestor of the approved head.
before=$(git -C "$PROJ" rev-parse --verify "refs/heads/$DEFAULT^{commit}")
if ! git -C "$PROJ" merge-base --is-ancestor "$before" "$MERGE_HEAD"; then
  echo "REFUSED: $BRANCH is not a fast-forward of $DEFAULT (it has diverged)." >&2
  echo "Have the crewmate rebase $BRANCH onto $DEFAULT, then retry." >&2
  exit 1
fi

if [ "$DELEGATED" -eq 1 ]; then
  if ! fm_local_handoff_landing_released_identity "$SCRIPT_DIR" "$FM_HOME" "$STATE" "$ID" "$LANDING_BLOB"; then
    echo "error: $FM_LOCAL_HANDOFF_ERROR; refusing to merge" >&2
    exit 1
  fi
else
  hold_status=0
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    "$SCRIPT_DIR/fm-captain-hold.sh" open "$ID" --distinguish-absent || hold_status=$?
  case "$hold_status" in
    0)
      echo "error: task $ID is still held for the captain; release it before merging" >&2
      exit 1
      ;;
    1|3) ;;
    *)
      echo "error: could not determine whether task $ID is still held for the captain; refusing to merge" >&2
      exit 1
      ;;
  esac
fi
# Recheck after the approval read. Git's ref transaction below verifies and
# locks the approved ref together with the landing-branch update.
if { [ "$DELEGATED" -eq 0 ] && [ "$(fm_dod_local_done_head "$META")" != "$MERGE_HEAD" ]; } || ! local_head_matches; then
  echo "error: local done head or branch changed during approval check; refusing" >&2
  exit 1
fi
merge_status=0
# Stage the fast-forward with Git's two-tree checkout, which preserves local
# changes made since the clean-tree check and refuses obstructing files.
git -C "$PROJ" read-tree -m -u "$before" "$MERGE_HEAD" || exit $?
git -C "$PROJ" update-ref -m "merge $BRANCH: Fast-forward" --stdin >/dev/null <<EOF || merge_status=$?
start
verify $MERGE_REF $MERGE_HEAD
update refs/heads/$DEFAULT $MERGE_HEAD $before
prepare
commit
EOF
if [ "$merge_status" -ne 0 ]; then
  # The transaction left the landing branch untouched. Undo only the staged fast-forward;
  # the two-tree checkout also protects any intervening local edits here.
  git -C "$PROJ" read-tree -m -u "$MERGE_HEAD" "$before" || {
    echo "error: local merge refused and checkout restoration failed in $PROJ" >&2
    exit 1
  }
fi
if [ "$DELEGATED" -eq 0 ]; then
  fm_lock_release "$MERGE_META_LOCK" || true
  MERGE_META_LOCK=
  fm_lock_release "$MERGE_CONTROL_LOCK" || true
  MERGE_CONTROL_LOCK=
fi
[ "$merge_status" -eq 0 ] || exit "$merge_status"
after=$(git -C "$PROJ" rev-parse --short "refs/heads/$DEFAULT")
fm_lock_release "$MERGE_PROJECT_LOCK" || true
MERGE_PROJECT_LOCK=
# Opt-in fleet activity ledger (docs/fleet-ledger.md); off costs one file test.
[ ! -e "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/fleet-ledger" ] || FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE "$SCRIPT_DIR/fm-fleet-ledger.sh" merged "$ID" local || true

if [ "$DELEGATED" -eq 1 ]; then
  # The receipt is a plain record written into the child home's state
  # directory. It deliberately takes no lock in that home, because this path
  # already holds this home's landing lock and waiting on another home's lock
  # from here is what would deadlock the fleet.
  landing_failure=
  if ! fm_local_handoff_landing_publish "$DATA" "$LANDING_BLOB" "$ID" \
    "$(fm_local_handoff_field "$LANDING_BLOB" offer)" "$PROJ" landed "$(date +%s)"; then
    landing_failure="its landing record could not be completed"
  elif ! fm_local_handoff_publish_receipt "$OFFER_BLOB" "$PROJ" "$ID"; then
    landing_failure="its landing receipt could not be published"
  elif ! fm_local_handoff_landing_row_close "$DATA" "$ID"; then
    landing_failure="its landing row could not be closed"
  fi
  if [ -n "$landing_failure" ]; then
    echo "error: $CHILD_TASK landed in $DEFAULT ($before -> $after) but $landing_failure: $FM_LOCAL_HANDOFF_ERROR" >&2
    echo "The work is landed and nothing is lost. Finish acknowledging it with bin/fm-local-handoff.sh receipt $OFFER_FILE --landing $ID, which is safe to repeat, and do not tear the child task down until it succeeds." >&2
    exit 1
  fi
  echo "landed $CHILD_TASK at $EXPECT_HEAD into local $DEFAULT ($before -> $after) in $PROJ"
  echo "receipt=$(fm_local_handoff_receipt_path "$(fm_local_handoff_field "$OFFER_BLOB" child_home)/state" "$CHILD_TASK")"
else
  echo "merged $BRANCH into local $DEFAULT ($before -> $after) in $PROJ"
fi
