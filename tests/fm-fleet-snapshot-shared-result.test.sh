#!/usr/bin/env bash
# Behavior tests for the fleet snapshot's shared result and its read-only live
# reads: back-to-back and concurrent callers share one computed result, any
# tracked state or backlog change is visible on the very next read, a damaged
# or expired shared result falls back to a live computation, and a snapshot
# never starts a Herdr server while it observes a Herdr-backed task.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SNAPSHOT="$ROOT/bin/fm-fleet-snapshot.sh"
TMP_ROOT=$(fm_test_tmproot fm-fleet-snapshot-shared-result)

REAL_JQ=$(type -P jq 2>/dev/null) || { echo "skip: jq not found"; exit 0; }

# tests/lib.sh turns the shared result off for every other suite; these cases
# exercise it, so each run states its own bound.
unset FM_SNAPSHOT_SHARED_MAX_AGE

# A fake herdr that records every call and reports its server stopped, so any
# attempt to start one shows up as a `server` call in the log.
make_herdr_home() {  # <name>
  local home=$TMP_ROOT/$1 fb
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects/wt"
  fb=$(fm_fakebin "$home")
  # The log path is fixed at write time: the server launch path clears FM_HOME.
  cat > "$fb/herdr" <<SH
#!/usr/bin/env bash
printf '%s\\n' "\$*" >> '$home/herdr.log'
case "\$*" in
  *status*--json*) printf '{"client":{"version":"0.9.0","protocol":22},"server":{"running":false}}\n'; exit 0 ;;
esac
exit 1
SH
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fb/no-mistakes"
  chmod +x "$fb/herdr" "$fb/no-mistakes"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  fm_write_meta "$home/state/mate-h.meta" \
    "window=fmtest:w1:p1" "backend=herdr" "worktree=$home/projects/wt" \
    "project=alpha" "harness=codex" "kind=secondmate" "mode=secondmate"
  printf 'working [at=1784540000]: started\n' > "$home/state/mate-h.status"
  printf '%s\n' "$home"
}

test_snapshot_never_starts_a_herdr_server() {
  local home out
  home=$(make_herdr_home herdr-no-start)
  out=$(PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_SHARED_MAX_AGE=0 \
    FM_SNAPSHOT_CREW_STATE_TIMEOUT=20 "$SNAPSHOT" --json) || fail "snapshot failed over a stopped herdr server"
  printf '%s' "$out" | "$REAL_JQ" -e '.tasks | map(.id) == ["mate-h"]' >/dev/null \
    || fail "snapshot lost the herdr task row: $out"
  [ -s "$home/herdr.log" ] || fail "the fixture never reached herdr, so the check proves nothing"
  if grep -q '^server' "$home/herdr.log"; then
    fail "a read-only snapshot started a herdr server: $(cat "$home/herdr.log")"
  fi
  pass "a snapshot observes a herdr task without starting a herdr server"
}

fm_test_run \
  test_snapshot_never_starts_a_herdr_server
