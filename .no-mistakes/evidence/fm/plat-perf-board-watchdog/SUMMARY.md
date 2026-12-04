# Owner-watchdog before/after (base 5f961167 vs target 5881b83a)

Each run starts one real lavish runner in a fresh, private lab FM_HOME via `fm-procevent.sh register` + `reconcile`. The guard's subtree is traced with `strace -f` (clone/clone3/fork/vfork/execve). CPU comes from the guard's /proc/<pid>/stat utime/stime plus its reaped children's.

| Measure (one board, shipped defaults) | Base | Target |
| --- | --- | --- |
| Guard sleep per tick | 7.5 s | 15 s |
| Forks per tick | 33 | 17 |
| Execs per tick | uname 5, stat 5, id 2, perl 1, cat/od/tr 1 each, sleep 1 | stat 2, perl 1, cat/od/tr 1 each, sleep 1 |
| New processes per second per board | 4.2 | 1.1 |
| New processes per second, 40 boards | ~168 | ~45 |
| Guard CPU over 90 s (user+sys) | 1.60 s (1.78 % of one CPU) | 0.34 s (0.38 %) |
| Guard kernel CPU over 90 s | 1.31 s (1.46 %) | 0.27 s (0.30 %) |
| Kernel CPU share, 40 boards | ~0.58 CPU | ~0.12 CPU |

Measured on a 12-core host with load around 7, so the absolute CPU numbers are noisy, but the ratio held in every run (2 s interval over 60 s: 7.99 s to 4.35 s).
The perl monotonic-clock read stays at one per tick: the fast clock path was removed by the recorded review decision.

Guard behavior on the target (lease 4 s, check 2 s): it stops the runner after lease expiry (5.2 s), stops it after the state root is replaced (2.0 s), and keeps a live, refreshing owner's runner for 25 s.
