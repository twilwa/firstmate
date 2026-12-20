# fm-contributions poll/owned: live validation (base f8bfb587 vs target 68444c6a)

All runs drove the real `bin/fm-contributions.sh` (base taken with `git archive f8bfb587 bin`; target = run worktree)
against disposable homes in /tmp built by `fixture-gen.py`. A fake `gh` (`fake-gh.sh`, generalized from
tests/fm-contributions.test.sh forge_home) stands in for the forge only. Per-call forge latency (FAKE_GH_DELAY) applied only to the watcher-check runs (0.5 s, or 3.5 s where stated); the owned, edge and guard runs used no added latency.
The host's 1-min load was about 11-18 throughout, close to the reported 9-15.

## Main-home shape: 627 record files, 868 URLs, 855 final, 13 open
fixture check: {"files":627,"records":868,"final":855,"open":13,"urls":868}

| command | base | target |
|---|---|---|
| `owned` (read-only, no forge) | 9.90 s | 2.03 s |
| watcher check `timeout 30 bash state/contributions.check.sh` | rc=0, 16.9 s | rc=0, 9.3 s |
`owned` output: byte-identical (cmp) between base and target.
Forge reads of final PRs during the check: 0 in both.

## Growth with history (owned, 13 open URLs held constant)
| home | base | target | outputs |
|---|---|---|---|
| 1x: 627 files / 868 records | 9.9 s | 2.0 s | identical |
| 2x: 1254 files / 1723 records | 27.9 s | 3.3 s | identical |
| 4x: 2508 files / 3433 records | 91.0 s | 6.7 s | identical |
Base grows quadratically and target linearly.

## Reproducing the reported timeout: 2x home through the watcher's exact check command
base 2x cycle1:   load1=16.35 rc=124 (TIMED OUT) elapsed=30.1s core-PR-reads=0 final-PR-reads=0
target 2x cycle1: load1=16.62 rc=0 elapsed=13.7s core-PR-reads=3 final-PR-reads=0
target 2x cycle2: load1=16.63 rc=0 elapsed=9.9s  core-PR-reads=2 final-PR-reads=0
Base spent the whole 30 s before any forge read (local per-record work), the symptom in the intent.
Target leaves the forge budget room within the bound.

## Behavior unchanged (edge home: shared URL, retired+backlog-linked, backlog-only link, duplicate URL in one task, issue, prefix-named tasks pfx/pfx-long)
- owned output identical; the retired pair is excluded and the backlog-only link reports recorded:[]
- poll: stdout, every data/*/contributions.json, and state/contributions-poll.json are identical; the core forge-read order is identical (5003 1001 1002). Only the parallel read wave interleaves differently.
- scheduling with mixed checked_at, prior attempts, and an errored record: both read 1002 5003 1001, matching the order computed independently from the documented rule (later of attempt and error-free checked_at; oldest first)
- unreadable-record guards (owned rc / poll warning; identical in base and target):
  - pfx-long 1048577 B -> owned rc=1 "1 unreadable"; poll "1 unreadable durable record(s)"; pfx unaffected
  - pfx-long exactly 1048576 B -> accepted (rc=0, no warning)
  - pfx 1048577 B -> 1 unreadable; pfx-long unaffected
  - pfx record symlinked -> 1 unreadable
  - two oversized records -> 2 unreadable

## Main-home shape with a slow forge (3.5 s per gh call), watcher's exact check command
base 1x slow-forge:   load1=28.75 rc=124 (TIMED OUT) elapsed=30.2s
target 1x slow-forge: load1=23.87 rc=0 elapsed=18.1s
With a 0.5 s forge, base did not time out at 1x (16.9 s). The timeout reproduced at 1x with a slow forge and at 2x with the 0.5 s forge.

## Repository tests (systemd-run --user --scope -p MemoryMax=2G -p CPUQuota=200%, host load 15-22, above the plan's <10 threshold)
- tests/fm-contributions-reraise.test.sh: exit 0, 20/20 ok (193 s)
- tests/fm-contributions.test.sh: the full file at this load ran about 3 tests in 3 minutes and was stopped. These functions were run in isolation instead:
  - test_final_records_cost_no_process_per_record: PASS on target; FAIL on base bin ("owned started 18 jq/wc processes for 5 final records but 74 for 61")
  - test_many_settled_records_keep_the_poll_inside_the_check_bound: PASS
  - test_many_settled_records_beside_a_malformed_one_keep_the_poll_inside_the_check_bound: PASS
