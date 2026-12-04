# per-cycle counts between successive "sleep 15" execs
/execve\("[^"]*sleep", \["sleep", "15"/ { if (c>0) { printf "cycle %d: forks=%d execs=%d od=%d stat=%d inactive_scan=%d ps=%d cat=%d\n", c, f, e, od, st, ir, ps, ca } c++; f=e=od=st=ir=ps=ca=0; next }
c==0 { next }
/ clone\(| clone3\(| fork\(| vfork\(/ { f++ }
/execve\(/ { e++ }
/execve\("[^"]*\/od"/ { od++ }
/execve\("[^"]*\/stat"/ { st++ }
/execve\("[^"]*fm-inactive-reconcile.sh"/ { ir++ }
/execve\("[^"]*\/ps"/ { ps++ }
/execve\("[^"]*\/cat"/ { ca++ }
