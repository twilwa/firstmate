# Firstmate portable test shards

`bin/fm-test-run.sh` owns portable lane composition and execution.
`bin/fm-test-isolation-proof.sh` owns the proven-isolated candidate set.

## Verification inputs

Serial balance hints come from serial runs of the real lanes on `ubuntu-latest`; pool hints come from four-worker runs, as [Pool budget guard](#pool-budget-guard) describes.
The concurrent isolation proof in [fm-test-isolation-proof.md](fm-test-isolation-proof.md) establishes concurrency safety, while the current pool hints come from fork CI pool artifacts, as [Pool budget guard](#pool-budget-guard) records.
Local timings are not interchangeable with CI timings: platform and machine load can affect each script differently and change their relative weights.

The serial hint table was refreshed on 2026-10-29 from the four newest hosted fork main runs: [40664798225](https://github.com/twilwa/firstmate/actions/runs/40664798225), [40673507764](https://github.com/twilwa/firstmate/actions/runs/40673507764), [40703025845](https://github.com/twilwa/firstmate/actions/runs/40703025845), and [40796972623](https://github.com/twilwa/firstmate/actions/runs/40796972623).
Each hint is the script's slowest successful `duration_ms` across those runs' `fm-test-timing-portable-*` lane artifacts, with the exceptions below.
Per-script run-to-run variance is large on hosted runners: `tests/fm-captain-hold-lifecycle.test.sh` measured between 454829 ms and 671795 ms across those four runs, so a single run's sample is not a packing weight.
That script runs on a serial shard (see [Portable pool lane](#portable-pool-lane)).
Run 40703025845 failed only on a cancelled macOS job; every portable lane in it succeeded.
The refresh covered all 263 serial members and the 25 pool members, whose serial samples come from the serial lanes those runs used before the pool existed; `--estimate-ms` and the scheduling of selections other than the pool read them. An existing live-capability skip is a portable-runner measurement, not a timing claim for the unavailable live integration.
A failed script's duration is excluded even when its lane uploaded an artifact, and a cancelled job's wall time is only a lower bound, so its unfinished or never-started scripts have no completed sample.
Collect successful per-script measurements for every member before calculating a split.
Observed values are packing weights, not an upper bound on future durations.

The supervision host cases run as four scripts on the shared fixture in `tests/supervision-host-helpers.sh`: `tests/fm-supervision-host-drain.test.sh` (report, dispatch, BRANCH OUTCOMES), `tests/fm-supervision-host-hook.test.sh` (Claude Stop-hook re-arm and hand-back), `tests/fm-supervision-host.test.sh` (host loop wakes, closes, mirror, return), and `tests/fm-supervision-host-park.test.sh` (latch, park boundary, compaction, lock ownership).
The wake triage cases likewise run as four scripts on `tests/watch-triage-helpers.sh`: `tests/fm-watch-triage.test.sh`, which keeps the stock-Bash churn case the macOS lane runs by name, `tests/fm-watch-triage-pause.test.sh`, `tests/fm-watch-triage-wedge-defer.test.sh`, and `tests/fm-watch-triage-busy.test.sh`.
The four supervision-host scripts, `tests/fm-watch-triage-pause.test.sh`, `tests/fm-watch-triage-wedge-defer.test.sh`, and every script the 2026-10-30 upstream merge added carry upstream's hints rather than samples from the fork refresh above, because the fork's earlier two-way splits of both suites were replaced; upstream derived the four supervision-host hints from local `duration_ms` scaled by about 2.3 for CI.
Replace them with fork timing-artifact maxima at the next refresh.
Upstream later moved part of `tests/fm-captain-hold-lifecycle.test.sh` into `tests/fm-captain-hold-teardown.test.sh` (shared fixtures in `tests/captain-hold-helpers.sh`) and part of `tests/fm-watch-triage.test.sh` into `tests/fm-watch-triage-busy.test.sh`.
Until fork CI measures the four files, their hints split the parent hints by upstream's provisional shares: the fork's measured 671795 ms for the captain-hold parent and the inherited upstream 592950 ms for the watch-triage parent, giving 374540 ms and 297254 ms for the captain-hold pair, 395300 ms and 197650 ms for the watch-triage pair.
The `tests/fm-pr-merge.test.sh` cases run as five pool members on the shared fixture in `tests/pr-merge-helpers.sh`: `tests/fm-pr-merge.test.sh` (GitHub merge, outcome reads, merge queue, arguments, durable outcome reports, backlog gate, squash summary), `tests/fm-pr-merge-checks.test.sh` (required and red checks, their waivers, check-run supersession), `tests/fm-pr-merge-heads.test.sh` (base-modified recovery, behind-branch updates, expected head), `tests/fm-pr-merge-forges.test.sh` (GitLab and Forgejo), and `tests/fm-pr-merge-away.test.sh` (away posture).
Until fork CI measures the five files serially, their serial hints split the parent's serial hint, the table's 461524 ms, by each file's share of the parent's per-case time; their pool hints are measured, as [Pool budget guard](#pool-budget-guard) records.
The shares, 24.2, 23.8, 18.4, 17.5, and 16.1 percent in the order above, come from the per-case output timestamps of the parent's serial CI lane in run [40796972623](https://github.com/twilwa/firstmate/actions/runs/40796972623); the 34 cases with no sample in that run are estimated from their merge-entrypoint calls at that run's mean time per call.
`tests/fm-test-run.test.sh` now runs on a serial shard (see [Portable pool lane](#portable-pool-lane)), and its 938020 ms serial hint is provisional: its 340925 ms serial sample scaled by the growth of its contended pool sample from the proof's 537700 ms to the slowest completed 1479426 ms, in fork main run [50415628896](https://github.com/twilwa/firstmate/actions/runs/50415628896).
Adding it moved the largest serial shard above the packing target, so the lane gained a fifteenth shard.
Replace these six provisional serial hints with fork timing-artifact maxima at the next refresh.
The native-Windows-only `tests/fm-pi-windows-shell-invocation.test.sh` retains its separate 5121 ms Git Bash measurement instead of a portable capability skip.

The upstream additions retain their provisional local serial measurements until a fork CI refresh replaces them with Ubuntu timing-artifact maxima:

- `tests/fm-capacity-auto.test.sh` 36243 ms, `tests/fm-lane-capacity-integration.test.sh` 48000 ms, and `tests/fm-lane-vitals.test.sh` 5077 ms, from a loaded macOS host on 2026-11-08.
- `tests/fm-stow-guard.test.sh` 30000 ms, above a 27436 ms macOS sample on 2026-11-09.
- `tests/fm-herdr-projected-cd-live-e2e.test.sh` 28000 ms, above a successful 27692 ms Herdr 0.9.5 macOS arm64 sample on 2026-11-03.
- `tests/fm-claude-account-quota.test.sh` 2492 ms, the slowest of five Linux samples on 2026-10-27.
- `tests/fm-install-herdr.test.sh` 1000 ms, above five Linux samples of 155-223 ms on 2026-11-04.
- `tests/fm-lavish-url.test.sh` 30000 ms, above three Linux samples of 25148-26650 ms on 2026-11-08.
- `tests/fm-live-lab-isolation.test.sh` 6459 ms, the slowest of six Linux samples in a private `unshare -Urm` /tmp on 2026-10-29.
- `tests/fm-remote-herdr-identity.test.sh` 6158 ms, from a successful macOS arm64 sample on 2026-11-08.
- `tests/fm-silence-check.test.sh` 29575 ms, from a successful Linux sandbox sample on 2026-12-08; adding it moved the largest serial shard above the packing target, so the lane gained a fourteenth shard.

The 2026-12-10 upstream merge added scripts whose hints come from upstream's committed CI timing table, which this runner does not read, rather than from fork CI; replace them with fork timing-artifact maxima at the next refresh:

- `tests/fm-codex-account-quota.test.sh` 302 ms, `tests/fm-pi-bash-timeout.test.sh` 304 ms, `tests/fm-pr-follow.test.sh` 6252 ms, `tests/fm-pr-follow-live-e2e.test.sh` 10469 ms, `tests/fm-primary-boot.test.sh` 1512 ms, `tests/fm-primary-hook-scope.test.sh` 4122 ms, `tests/fm-spawn-secondmate-pool.test.sh` 3560 ms, `tests/fm-watch-beacon-progress.test.sh` 41186 ms, and `tests/fm-watch-meta-index.test.sh` 2703 ms are upstream's 2026-12-03 Ubuntu CI medians, not slowest samples.
- `tests/fm-ask-freshness.test.sh` 1000 ms is upstream's provisional value, above the slowest of five successful local macOS arm64 samples (613-635 ms) on 2026-11-13.
- `tests/fm-abacusai-harness.test.sh` 35000 ms is upstream's local Linux arm64 run time, pending a CI measurement; upstream's own 15000 ms table value was lowered to fit its shard layout rather than measured, and macOS arm64 runs took up to 46979 ms.
- `tests/fm-abacusai-signals-live-e2e.test.sh` 345 ms is the slowest of three skipped opt-in runs (328-345 ms) on a macOS arm64 host.
- `tests/fm-mail-check.test.sh` rises from the fork's 8121 ms sample to 25420 ms, adding the 17299 ms upstream added for the budget timeouts its new `.env` budget cases wait out.
- `tests/fm-progress-sweep.test.sh`, `tests/fm-contributions-reraise.test.sh`, and `tests/fm-spawn-shell-history-ignorespace.test.sh` have no measurement on either side and pack on the 45000 ms default.

Hints are not a formality: without one a script packs on the 45000 ms default, which can sit it beside a shard already holding more than eighteen minutes of measured work, so that shard would really have run well past the 20-minute target the guard reserves while the coverage guard still passed.
The wedge-cap suites retain the fork's newer timing-artifact maxima rather than replacing them with the older upstream CI measurements.
`test_portable_serial_packing_budget_boundary` now pins every other fixture script to 1 ms, so packing exactly at the 1200000 ms budget is accepted and one millisecond above it is refused even when real serial members have no hint.
The coverage-guard test owns modeled real-hint headroom under that budget.
`tests/fm-backend-t3code.test.sh` and `tests/fm-t3-mcp.test.sh` run in the portable pool, so their values sit in `portable_pool_weight_hints`: every case id the backend suite spawns carries a per-run suffix and its cleanup removes only the `/tmp/fm-<id>` directories that run created, and both suites passed running concurrently with each other and beside another parallel suite (see [`fm-test-isolation-proof.md`](fm-test-isolation-proof.md)).

## Portable pool lane

The `portable-pool` lane is the complete proven-isolated set on one CI job,
run by the production runner under `--jobs 4` bounded concurrency.
The runner refuses `--lane portable-pool` with `--jobs` above `PORTABLE_POOL_WORKERS`, so the CI command cannot run the pool above the proven worker count.
`tests/fm-captain-hold-lifecycle.test.sh` and `tests/fm-test-run.test.sh` are isolated but run on serial shards, because under four-worker contention they used about 81 percent and up to 99 percent of the 1500-second per-file bound.
`tests/fm-test-run.test.sh` spends most of its time in a few cases that walk the whole runner, so a split would not spread its load evenly.
Fork main runs [50415628896](https://github.com/twilwa/firstmate/actions/runs/50415628896) and [50443368946](https://github.com/twilwa/firstmate/actions/runs/50443368946) killed `tests/fm-pr-merge.test.sh` at that bound after 150 and 156 of its 170 cases, so those cases run as five pool members, none above about a quarter of the parent's time ([Verification inputs](#verification-inputs)).
[`tests/fm-pi-primary-types.test.sh`](../tests/fm-pi-primary-types.test.sh) owns its typecheck dependencies independently of the lane's installed Pi runtime.
[`bin/fm-test-run.sh`](../bin/fm-test-run.sh) holds the duration values in `portable_pool_weight_hints`, which schedule the pool's workers longest-first, and the worker bound in `PORTABLE_POOL_WORKERS`.
Read the derived packing estimates with that runner's `--check-coverage`; its header and `--help` own the output fields and the selection-specific `--list-scheduled` weight rules.
The lane membership itself is derived from the proven set, so the coverage guard compares the lane against `bin/fm-test-isolation-proof.sh --list` rather than a second literal list.
The CI cap is the dedicated portable tier in [Timeouts](#timeouts) below.

### Pool budget guard

`portable_pool_weight_hints` holds durations measured under four-worker contention, so the guard's makespan models the pool job's wall time rather than a serial floor.
The values were refreshed on 2026-12-19 from the pool artifacts of fork runs [48913140415](https://github.com/twilwa/firstmate/actions/runs/48913140415), [49669361697](https://github.com/twilwa/firstmate/actions/runs/49669361697), [49724005383](https://github.com/twilwa/firstmate/actions/runs/49724005383), [50415628896](https://github.com/twilwa/firstmate/actions/runs/50415628896), [50424404483](https://github.com/twilwa/firstmate/actions/runs/50424404483), [50443368946](https://github.com/twilwa/firstmate/actions/runs/50443368946), [50499753867](https://github.com/twilwa/firstmate/actions/runs/50499753867), and [50504591255](https://github.com/twilwa/firstmate/actions/runs/50504591255).
Each value is the script's slowest successful `duration_ms` across the runs whose head already contains the script's latest change.
The failed main runs 49724005383, 50415628896, 50443368946, and 50504591255 contribute only their successfully completed scripts; the first three ran with the unsplit `tests/fm-pr-merge.test.sh` and with `tests/fm-test-run.test.sh` in the pool, so their samples may be more contended than the current layout's.
The five `tests/fm-pr-merge*.test.sh` values come from the two runs of the split files, PR run 50499753867 and main run 50504591255.
`tests/fm-park.test.sh`'s four-worker isolation proof is recorded separately in `fm-test-isolation-proof.md`.
`--check-coverage` models the pool as the four-worker makespan of those hints, packed longest-first, and refuses a makespan above `PORTABLE_POOL_MAX_WEIGHT_MS` (`pool_budget_ms`, 1400000 ms).
It also refuses the ceiling itself unless the 60-second setup allowance plus the ceiling plus the 1500-second per-file bound stays below the pool job timeout (`pool_timeout_min`), so any pool it accepts leaves a hung file room to fail by name.
Today that is 60 + 1400 + 1500 = 2960 seconds against 3000.
`PORTABLE_POOL_TIMEOUT_MINUTES` in `bin/fm-test-run.sh` and the pool job's `timeout-minutes` in `.github/workflows/ci.yml` must agree; `tests/fm-ci-workflow.test.sh` holds them together and checks the same rule against the parsed workflow's per-file bound.
When the guard trips, refresh the pool hints or move work out of the pool rather than raising the timeout.

[`tests/fm-test-run.test.sh`](../tests/fm-test-run.test.sh), in `test_portable_pool_stays_fully_hinted_and_bounded`, requires every pool member to have a hint and the modeled makespan to stay inside the budget, and `test_portable_pool_wall_budget_boundary` verifies acceptance exactly at the budget and at the largest ceiling the timeout allows, and refusal one millisecond past either.
Its scheduling regressions also check pool-hint scheduling for the pool and proven-isolated selections and preserve serial-weight scheduling for other selections.
These checks do not detect a script outgrowing an existing hint or establish measured job headroom.
Refresh `portable_pool_weight_hints` with the slowest successful `duration_ms` per script from several CI runs' `fm-test-timing-portable-pool` artifacts, including at least one green run, whenever the pool gains scripts or a member grows materially.

The remote-secondmate lifecycle hint is 1005249 ms, its completed, passing `FM_TEST_END` sample from Ubuntu run [41289019354](https://github.com/kunchenguid/firstmate/actions/runs/41289019354). Rex lifecycle coverage outgrew the previous 345655 ms hint; serial shard 9 then reached the 30-minute job cap while running later tests. Eleven serial shards accommodate the refreshed weight within the unchanged modeled budget and timeout policy. This is a completed-script measurement from a partial run, not a successful whole-shard timing or a guarantee of future headroom.

## Portable serial remainder

`portable-serial` includes every `tests/*.test.sh` that is neither proven-isolated nor `real-herdr-gated`.
It keeps watcher, lock, AFK, real tmux, daemon, secondmate lifecycle, bootstrap, the `live-harness-optin` family, GUI-backend, and other unproven work serial.
Membership is derived rather than enumerated, so a newly added test lands here by default.

## Portable serial CI shards

On green CI run [30725985757](https://github.com/kunchenguid/firstmate/actions/runs/30725985757), that remainder accumulated 19m04s of script time against a 20-minute job timeout.
On [PR 1495](https://github.com/kunchenguid/firstmate/pull/1495), its main step ran about 19m51s before the job was cancelled at that boundary.
`portable-serial-<k>of<n>` splits it across `n` separate CI runners.
Each shard is still strictly serial in itself, and separate runners mean no two of these stateful scripts ever share a machine, so the split needs no concurrency isolation proof.

`bin/fm-test-run.sh` owns `n` and refuses any lane whose `of<n>` disagrees with it.
`.github/workflows/ci.yml` derives the same `n` from `strategy.job-total` rather than a literal, so changing the shard count in either file without the other fails the lane loudly instead of leaving part of the required suite unrun.

Assignment is longest-processing-time bin packing over per-script duration hints embedded in `bin/fm-test-run.sh`.
[Verification inputs](#verification-inputs) owns the measurement provenance and exceptions.
A script with no hint gets the conservative `PORTABLE_SERIAL_DEFAULT_WEIGHT_MS` default.
Hints only affect balance: the coverage guard keeps the partition complete and disjoint whatever they say, so a stale hint costs a slower shard rather than lost coverage.
Balance is still worth keeping current, because enough unmeasured scripts let one shard carry more than twice another shard's real work and reach the job cap while another runner sits idle.
`bin/fm-test-run.sh --check-coverage` reports the unmeasured share as `serial_unhinted=` and refuses past `PORTABLE_SERIAL_MAX_UNHINTED_PERCENT`.
That catches missing hints, not stale existing hints: the host suite still had a 41512 ms hint after growing to over 1000 seconds in CI, so the old split placed it beside another 12 minutes of work while passing the guard.
Refresh the hints whenever a serial member grows materially or the lane gains scripts, rather than waiting for missing-hint coverage to trip.

`bin/fm-test-run.sh` owns the per-shard packing, so its `--check-coverage` output is the current account of lane size and coverage rather than a copied inventory.
Its header and `--help` own the modeled-budget check and output fields; read the current estimates from `--check-coverage` instead of retaining copied lane sums here.
[`tests/fm-test-run.test.sh`](../tests/fm-test-run.test.sh), in `test_portable_serial_packing_budget_boundary`, verifies acceptance exactly at the budget and refusal one millisecond above it through the executable runner.
The watch-triage suite is four serial members so no one file occupies a whole CI shard: `tests/fm-watch-triage.test.sh` (classifier, signal/turn-end absorb, wedge ladder, gone endpoints), `tests/fm-watch-triage-busy.test.sh` (TERM, busy-pane age, timer repair, write deferral, procevent, heartbeat/afk hand-off, exit picker), `tests/fm-watch-triage-pause.test.sh` (declared waits, captain-call holds, pause transitions, away/quiet holds, paused-until and background-job waits; hint 466750 ms), and `tests/fm-watch-triage-wedge-defer.test.sh` (wedge-threshold deferrals; 13 tests, hint 526980 ms).
The pause and wedge-defer hints, and the 592950 ms hint of the earlier file the first two split from (divided as described in [Verification inputs](#verification-inputs)), are the per-file sums of per-test durations from the slowest CI sample, run [40280579086](https://github.com/kunchenguid/firstmate/actions/runs/40280579086), rounded up, replacing the 1074843 ms single-file sample that sat in a serial shard with about 27.8 minutes of tests against the 30-minute job cap.
The estimates use per-file maxima from different runs, not measured rebalanced jobs or an end-to-end latency guarantee.
Each observed completed portable job adds at most 30 seconds beyond its summed scripts in the 2026-09-30 runs [36583881812](https://github.com/kunchenguid/firstmate/actions/runs/36583881812), [36658498535](https://github.com/kunchenguid/firstmate/actions/runs/36658498535), [36663947738](https://github.com/kunchenguid/firstmate/actions/runs/36663947738), [36664663190](https://github.com/kunchenguid/firstmate/actions/runs/36664663190), and [36669175457](https://github.com/kunchenguid/firstmate/actions/runs/36669175457).
Even so, a few runs' samples do not establish a P95 or guarantee future headroom.
Job timeouts remain hang tripwires under the policy in [Timeouts](#timeouts) below; they are not the desired healthy duration.
`tests/fm-ci-workflow.test.sh` compares the parsed CI matrix to the executable runner lanes, and the runner rejects parallel `--jobs` on a serial lane even when that shard has only one member.

Refresh the CI-derived hints by downloading the per-shard timing artifacts from several green CI runs and replacing the `portable_serial_weight_hints` table in `bin/fm-test-run.sh` with the slowest measured `duration_ms` per `path`, using only runs newer than any change that rewrote a script:

```sh
for run in <run-id> <run-id> <run-id> <run-id>; do
  gh-axi run download "$run" -R twilwa/firstmate --dir "/tmp/fm-serial/$run"
done
find /tmp/fm-serial -name 'fm-test-timing-*.json' ! -name '*aggregate*' \
  -exec jq -r '.scripts[] | select(.exit == 0) | [.path, .duration_ms] | @tsv' {} \; \
  | awk -F'\t' '$2 > m[$1] { m[$1] = $2 } END { for (p in m) print p, m[p] }' \
  | LC_ALL=C sort > /tmp/fm-serial/all-hints.txt
# The artifact glob also matches the pool and Herdr lanes; keep only members of
# the serial lane, and carry over the table's existing pool-member rows, which
# no current lane measures serially, before replacing the table.
join -j 1 \
  <(bin/fm-test-run.sh --list --lane portable-serial | LC_ALL=C sort) \
  /tmp/fm-serial/all-hints.txt
bin/fm-test-run.sh --check-coverage
```

A timed-out shard may upload no artifact, so include a complete green run or the slowest scripts go unmeasured in exactly the shard that needs them most.
Completed shards from a partial run can supplement that complete baseline, but never treat missing tail scripts or the timeout duration as successful samples.
Measure native-Windows-only scripts through the focused Git Bash runner and retain that `duration_ms` separately, because the portable CI shards skip them.

## Coverage guard

`bin/fm-test-run.sh --check-coverage` verifies that the portable-pool lane equals the proven-isolated set.
It also verifies that the pool, portable serial lane, and real-Herdr family are disjoint and cover every `tests/*.test.sh` script.
It separately verifies that the portable serial CI shards are non-empty, disjoint, and together equal the portable serial lane.
Its serial hint-coverage and modeled-budget checks are described in [Portable serial CI shards](#portable-serial-ci-shards), and its pool wall check in [Pool budget guard](#pool-budget-guard); none of them replaces inspection of actual CI timing artifacts.

## Timing artifacts

The portable pool, each portable serial shard, and the Herdr lane upload runner-generated timing JSON.
The runner atomically checkpoints that JSON after each completed file, including timeouts, so completed-file evidence survives if the job is killed while later files are still running.
`bin/fm-test-run.sh --aggregate-json` creates the combined summary artifact.
The timing-aggregate job then runs `bin/fm-ci-budget-warn.sh`, which emits a GitHub warning annotation (never a failure) when a test lane's measured command time is at or above 2120 seconds or a lint partition's is at or above 20 minutes; the script header derives both budgets.
The test-lane budget sits above the portable tier rule's 1440-second window on purpose: green fork-main runs 44968483637 and 45366808146 measured serial shards at up to 1785 and 1510 seconds against about 1180 modeled, so a contended shard's command time already exceeds the window that keeps the 1500-second per-file bound inside the 50-minute cap, and a file that starts late in such a shard is not guaranteed to fail by name before the job cap.
`.github/workflows/ci.yml` owns the exact artifact names and aggregation wiring.

## Lint partitions and end-to-end latency

`bin/fm-lint.sh` owns four canonical CI partitions, each attempting full source-aware ShellCheck analysis on every root but the header's known-heavy list with one worker by default and running workflow validation and backend-purity checks.
Partition packing is longest-first over measured per-root durations in `fm_lint_root_duration_hints`, refreshed from the `*.roots.tsv` telemetry sidecars uploaded as `fm-lint-telemetry-*` artifacts; a root without a measurement packs on `FM_LINT_DEFAULT_ROOT_WEIGHT_MS`.
The current table was refreshed on 2026-11-25 from the sidecars of four full-set runs: [45668223859](https://github.com/twilwa/firstmate/actions/runs/45668223859), [45544062045](https://github.com/twilwa/firstmate/actions/runs/45544062045), [45529459572](https://github.com/twilwa/firstmate/actions/runs/45529459572), and [45532696616](https://github.com/twilwa/firstmate/actions/runs/45532696616).
Each value is the root's median completed duration across them: an `end` record with rc 0 and reason `ok` or `memory-fallback`; the median keeps one slow runner from inflating a root's weight.
A known-heavy root (the script header owns that list) skips its source-following attempt, so its value is that median scaled by its sandboxed no-source share of both attempts until telemetry records it running alone.
All 651 canonical roots have a sample.
The smaller root sets and sequential workers limit peak ShellCheck memory without dropping any checks.
Pull requests pass `--changed` so only the canonical-set files changed since the merge-base are analyzed, still with `--external-sources` and full dataflow.
A change to lint definition files (`bin/fm-lint.sh`, `bin/fm-lint-cache-lib.sh`, `bin/fm-lint-workflows.sh`, the pinned installers, or `bin/fm-timeout-lib.sh`), including a delete or rename of any of those paths, upgrades that PR to the full canonical set.
A change to a file that another canonical script sources, found from `# shellcheck source=` directives rather than a hand list, also upgrades to the full set so an unchanged consumer cannot hide a new ShellCheck finding from the PR and then fail the full gate on main.
A delete or rename of that helper counts, including the old path of a rename.
Main pushes keep the full canonical gate.
CI caches the pinned ShellCheck and actionlint binaries and skips the download when the pin is already present.
Each lint partition also restores and saves a per-root ShellCheck pass cache with `actions/cache`, so a root whose exact key holds a recorded pass is not linted again; `bin/fm-lint-cache-lib.sh` owns the key, the entry format, and the rule that only a recorded pass is ever replayed.
Every cached run prints its hits and misses and uploads them per root as the `*.cache.tsv` sidecar beside its telemetry.
The scheduled `.github/workflows/lint-nightly.yml` run lints every partition uncached and fails naming any stale key it proves against the restored cache or the same commit's cached run.
CI requires its per-root bounds, so an unenforceable deadline or address-space limit refuses lint rather than running uncapped; the script header owns the envelope, per-root execution contract, memory fallback, and known-heavy list.
Its `--list-files` interface exposes partition membership; `tests/fm-lint.test.sh` verifies complete/disjoint executed roots, `--changed` source-aware analysis, definition-file upgrades, and fallback reporting.
The workflow uploads each partition's quiet telemetry plus its per-root lifecycle sidecar to distinguish analysis cost, memory use, and host contention.
No fast mode or paid runner provisioning is part of this layout.

The longer-term performance objective remains a complete green run under fifteen minutes including start delay, but the four watch-triage members still sum to about 26 minutes of CI test time.
The immediate packing target is the runner's modeled script budget, not a claim that more shards alone can make an indivisible script faster.
The layout uses twenty-two long-lived Linux jobs (fifteen serial, one pool, Herdr, hc, four lint) plus macOS and the short timing aggregate and Full suite verdict jobs; insufficient shared account capacity can erase the packing gain.
Compare complete before/after runs, preserve cancelled and partial-run evidence, and measure a representative normal-run sample before claiming a P95 improvement.
The workflow retains per-PR supersession and keeps only the newest of close main pushes' runs, without changing the compliance workflow's event semantics.

## Local entry points

[CONTRIBUTING.md](../CONTRIBUTING.md) owns the local test policy and common entry points.
`bin/fm-test-run.sh --help` owns exact lane names, selection flags, and bounded `--jobs` mechanics.

## Timeouts

CI job timeouts follow one four-tier policy, so the workflow reads as a policy rather than as a collection of per-job numbers.
Every tier is a hang tripwire with headroom above the healthy duration, never a packing estimate or a runtime target.
A lane that reaches its tier bound needs investigation and a distribution or runtime fix, not a larger timeout to fit the same work.

| Tier | Jobs | Bound | Rationale |
|---|---|---|---|
| Fast | timing aggregate, Full suite verdict | 5 minutes | Seconds-long local work, so the tripwire only catches a hung runner. |
| Normal | lint partitions, macOS stock Bash | 30 minutes, one value shared by every job in the tier | One shared hang tripwire keeps every ordinary lint and compatibility lane on the same policy instead of allowing per-lane packing estimates or one-off caps to set the bound. |
| Portable test | portable pool, portable serial shards | 50 minutes, one value shared by every job in the tier, over a 1500-second per-file bound | Each job runs `bin/fm-test-run.sh --per-script-timeout-secs 1500`, so a hung file fails by name with exit 124 and its output, and the timing artifact still uploads. That happens only if the bound fires before the job cap. Each lane's cap must exceed a 60-second setup allowance plus its packing ceiling plus the per-file bound, and the coverage guard refuses a lane above its ceiling. Serial shard rule: `serial_budget_ms` caps each shard's serial hint sum at 1200 seconds, so 60 + 1200 + 1500 = 2760 seconds against 3000, and a file is covered when it starts within 25 minutes of job start. Pool rule: `pool_budget_ms` caps the four-worker makespan over contended pool hints at 1400 seconds, so 60 + 1400 + 1500 = 2960 seconds against 3000, and the guard also refuses a ceiling that breaks this sum. A file that starts later than its rule allows, because setup overruns its allowance or earlier files overrun their hints, can still hit the job cap as an unexplained timeout. |
| Heavy | Herdr | family-run step 20 minutes under a 75-minute job-level last-resort backstop | Healthy runs finish in about 7-10 minutes, so the step tripwire fails a wedged suite while the `always()` cleanup and timing upload still run, and the job cap only catches a hang outside that step. |

[`.github/workflows/ci.yml`](../.github/workflows/ci.yml) holds the executable values and names each job's tier beside its `timeout-minutes`.
[`tests/fm-ci-workflow.test.sh`](../tests/fm-ci-workflow.test.sh) holds the policy against the parsed workflow: every job belongs to exactly one tier, the workflow carries exactly four distinct job-level values, the fast tier stays within 5-10 minutes, the normal jobs share one 30-minute budget, the portable test jobs share one 50-minute cap that obeys each lane's rule above, and the Herdr family-run step is the 20-minute tripwire below its job backstop with an `always()` teardown after it.
A passing coverage guard does not establish a healthy job duration; refresh the healthy figures above from the lanes' uploaded timing artifacts.
