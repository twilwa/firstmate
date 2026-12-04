# fm-osc7501.sh watch and fm-supervision-host.sh park: before/after

Base b4d36dec vs target 863ec0c0, each script run for real in a disposable fixture home under /tmp (bash 5.2.21, Linux 6.8). Base and target ran side by side under the same host load.

## Cause 5: `fm-osc7501.sh watch` (one Devin worker, busy, `working` status line, default 2 s interval)

| metric | base | target |
|---|---|---|
| new processes/s (strace -f clone/fork, 20 s run, includes start-up and final record) | 19.35 | 9.00 |
| kernel CPU share (/usr/bin/time sys / elapsed, ~40 s run, whole watcher tree) | 1.84 s / 42.18 s = 0.044 | 0.82 s / 41.11 s = 0.020 |
| emitted OSC 7501 records | working, then idle on parent exit | identical bytes |

## Cause 8: `fm-supervision-host.sh park` (attended fixture home, default POLL=1, real fm-watch arm)

| metric (30 s steady parked window) | base | target |
|---|---|---|
| new processes/s from host + its non-arm descendants (strace -f --seccomp-bpf) | 11.69 | 0.97 |
| control: forks/s in the arm (fm-watch) tree, which this change leaves alone | 55.22 | 55.43 |
| host kernel CPU (/proc stime + cstime delta, 100 Hz ticks) | 117 ticks = 1.17 s / 30 s = 0.039 | 13 ticks = 0.13 s / 30 s = 0.004 |
| arm closed by TERM: host drops the arm record after (unstraced) | 0.764 s | 0.508 s |
| host SIGTERM'd mid-park with POLL=5: exits after | 1.260 s, rc 143, record + arm cleaned | 0.742 s, rc 143, record + arm cleaned |

New test `test_parked_host_waits_on_the_arm_without_polling` passes on target and fails on base (base logs `sleep 0.5` probes).
