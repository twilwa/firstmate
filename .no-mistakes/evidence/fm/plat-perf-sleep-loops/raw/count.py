import re,sys
st, info = sys.argv[1], sys.argv[2]
kv=dict(re.findall(r'(\w+)=(\S+)', open(info).read()))
host,arm=kv['host'],kv['arm']; t0,t1=float(kv['start']),float(kv['end'])
parent={}; events=[]
pend={}
for line in open(st):
    m=re.match(r'(\d+)\s+([\d.]+)\s+(.*)',line)
    if not m: continue
    pid,ts,rest=m.groups(); ts=float(ts)
    if re.match(r'(clone3?|v?fork)\(', rest):
        r=re.search(r'= (\d+)\s*$',rest)
        if r: parent[r.group(1)]=pid; events.append((pid,ts))
        elif 'unfinished' in rest: pend[pid]=ts
    elif 'resumed' in rest and re.search(r'(clone3?|v?fork) resumed',rest):
        r=re.search(r'= (\d+)\s*$',rest)
        if r: parent[r.group(1)]=pid; events.append((pid,pend.pop(pid,ts)))
def under(p,root,stop=None):
    while p:
        if p==stop: return False
        if p==root: return True
        p=parent.get(p)
    return False
host_tree=[e for e in events if t0<=e[1]<=t1 and under(e[0],host,arm)]
direct=[e for e in host_tree if e[0]==host]
arm_tree=[e for e in events if t0<=e[1]<=t1 and under(e[0],arm)]
d=t1-t0
print(f"window={d:.1f}s host_tree_forks={len(host_tree)} ({len(host_tree)/d:.2f}/s) host_direct={len(direct)} arm_tree_forks={len(arm_tree)} ({len(arm_tree)/d:.2f}/s)")
