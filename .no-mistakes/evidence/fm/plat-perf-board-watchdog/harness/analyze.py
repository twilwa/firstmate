import re,sys,collections
path,guard=sys.argv[1],int(sys.argv[2])
parent={}; events=[]  # (time, pid, kind, detail)
pend={}
for line in open(path):
    m=re.match(r'(\d+)\s+(\d+):(\d+):([\d.]+)\s+(.*)',line)
    if not m: continue
    pid=int(m[1]); t=int(m[2])*3600+int(m[3])*60+float(m[4]); rest=m[5]
    if '<unfinished ...>' in rest:
        pend[pid]=rest.split('<unfinished')[0]; continue
    r=re.match(r'<\.\.\. (\w+) resumed>(.*)',rest)
    if r: rest=pend.pop(pid,r[1]+'(')+r[2]
    c=re.match(r'(clone3?|v?fork)\(.*\)\s+=\s+(\d+)',rest)
    if c:
        child=int(c[2]); parent[child]=pid; events.append((t,pid,'fork',child)); continue
    e=re.match(r'execve\("([^"]+)", \[(.*?)\]',rest)
    if e and '= 0' in rest: events.append((t,pid,'exec',e[1]+' '+e[2]))
def under(p):
    while p is not None:
        if p==guard: return True
        p=parent.get(p)
    return False
ev=[x for x in events if under(x[1])]
sleeps=[x for x in ev if x[2]=='exec' and x[3].split()[0].endswith('/sleep') and parent.get(x[1])==guard]
ts=[x[0] for x in sleeps]
if len(ts)<3: print('too few ticks',len(ts)); sys.exit(1)
win=[x for x in ev if ts[0]<=x[0]<ts[-1]]
ticks=len(ts)-1
forks=sum(1 for x in win if x[2]=='fork')
execs=collections.Counter(x[3].split()[0].rsplit('/',1)[-1] for x in win if x[2]=='exec')
print(f'sleep_args={sorted(set(x[3].split(None,1)[1] for x in sleeps))}')
print(f'ticks={ticks} forks={forks} forks_per_tick={forks/ticks:.2f} tick_wall={ (ts[-1]-ts[0])/ticks:.3f}s')
print('execs_per_tick:',', '.join(f'{k}={v/ticks:.2f}' for k,v in execs.most_common()))
