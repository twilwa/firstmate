#!/usr/bin/env bash
# usage: cpu.sh <seconds> <label=pid>...
D=$1; shift; HZ=$(getconf CLK_TCK)
declare -A s0
rd() { awk '{print $14, $15, $16, $17}' /proc/$1/stat; }
for a in "$@"; do s0[$a]=$(rd ${a#*=}); done
sleep "$D"
for a in "$@"; do read u0 s0_ cu0 cs0 <<<"${s0[$a]}"; read u1 s1 cu1 cs1 <<<"$(rd ${a#*=})"
  user=$(( (u1-u0)+(cu1-cu0) )); sys=$(( (s1-s0_)+(cs1-cs0) ))
  awk -v l="${a%=*}" -v u=$user -v s=$sys -v hz=$HZ -v d=$D 'BEGIN{printf "%s: over %ds user %.2fs kernel %.2fs -> %.5f CPU (kernel %.5f CPU)\n", l, d, u/hz, s/hz, (u+s)/hz/d, s/hz/d}'
done
