Live lab: disposable FM_HOME from bin/fm-lab-home.sh create, private tmux server (tmux -L fm-lab under $LAB/tmux)
with 5 crew windows lab:fm-t1..t5 that print a changing clock, 5 tmux-backed task metas, settled status and
turn-ended files with primed seen markers. The real bin/fm-watch.sh ran with FM_HOME=$LAB. Head = this worktree,
base = git archive of 6949a8ca. Scripts are in scripts/ (lab.sh, runwatch.sh, latency.sh, forks.sh, checkwake.sh).
Default settings (FM_POLL=5, default 30 s grace): head stayed quiet for 30 s with the beacon refreshed, then woke 35.2 s after a
'blocked:' append to t3.status with "signal: <lab>/state/t3.status" (one poll + 30 s grace).
