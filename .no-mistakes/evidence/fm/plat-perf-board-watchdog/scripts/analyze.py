import os, re, sys, collections
d, root, label, tick = sys.argv[1], int(sys.argv[2]), sys.argv[3], float(sys.argv[4])
ev = {}  # pid -> list of (time, kind, detail)
for f in os.listdir(d):
    pid = int(f.split('.')[-1])
    lines = []
    for line in open(os.path.join(d, f)):
        m = re.match(r'(\d+):(\d+):([\d.]+) (\w+)\((.*)', line)
        if not m: continue
        t = int(m[1])*3600 + int(m[2])*60 + float(m[3])
        lines.append((t, m[4], m[5].rstrip()))
    ev[pid] = lines
def kids(pid):
    out = []
    for t, k, det in ev.get(pid, []):
        if k in ('clone','clone3','fork','vfork') and 'CLONE_THREAD' not in det:
            m = re.search(r'= (\d+)$', det)
            if m: out.append((t, int(m[1])))
    return out
created = []; execs = []
stack = [root]
while stack:
    p = stack.pop()
    for t, k, det in ev.get(p, []):
        if k == 'execve' and det.endswith('= 0') and p != root:
            prog = det.split('"')[1]
            execs.append((t, os.path.basename(prog)))
    for t, c in kids(p):
        created.append(t); stack.append(c)
sleeps = sorted(t for t, prog in execs if prog == 'sleep')
if len(sleeps) < 2:
    print(label, 'not enough ticks', len(sleeps)); sys.exit(1)
start, end = sleeps[0], sleeps[-1]
n_ticks = len(sleeps) - 1
in_win = [t for t in created if start < t <= end]
progs = collections.Counter(prog for t, prog in execs if start < t <= end)
win = end - start
print(f"{label}: guard pid {root}; steady-state window {win:.1f}s over {n_ticks} ticks (configured half-interval {tick}s)")
print(f"  processes created by the guard subtree: {len(in_win)} -> {len(in_win)/n_ticks:.1f} per tick, {len(in_win)/win:.3f} per second")
print(f"  programs exec'd in window: {dict(progs)}")
