#!/bin/bash
# Experiment only: one fixed-count density run.
#   run_fixed.sh LABEL CH_ENV TRIM_JSON ZSWAP(Y|N) [COUNT] [HOLD_SECONDS]
# Creates COUNT databases, holds them for HOLD_SECONDS with the light
# workload running, samples memory and latency every minute, and cleans up.
# Aborts only if the host gets dangerously short of memory.
label=$1; ch_env=$2; trim=$3; zswap=$4; count=${5:-200}; hold=${6:-360}
CP=ubi@148.251.36.81; HOST=root@78.46.102.116
log=/tmp/fixed_$label.log
: > $log
say() { echo "$(date -u +%T) $*" | tee -a $log; }
stop_sim() { ssh $CP 'pkill -TERM -x densim'; }
danger() {
  h=$(timeout 30 ssh $HOST 'tail -1 /root/sampler.log; awk "/full/ {print \$2}" /proc/pressure/memory' 2>/dev/null) || { echo "host unreachable"; return 0; }
  avail=$(echo "$h" | grep -o "avail=[0-9]*" | cut -d= -f2); full=$(echo "$h" | tail -1 | cut -d= -f2)
  [ -n "$avail" ] && [ "$avail" -lt 15 ] && { echo "available ${avail}G"; return 0; }
  awk -v f="$full" 'BEGIN {exit !(f >= 10)}' && { echo "memory stall ${full}%"; return 0; }
  return 1
}
sample() {
  local m d
  m=$(ssh $HOST 'v=$(pgrep -fc "cloud-hypervisor.*emslot"); s=$(( $(cat /sys/fs/cgroup/ember.slice/memory.current) / 1048576 )); a=$(awk "/MemAvailable/ {print int(\$2/1048576)}" /proc/meminfo); z=$(awk "/^Zswap:/ {print int(\$2/1024)}" /proc/meminfo); p=$(awk "/some/ {print \$2}" /proc/pressure/memory); echo "vms=$v ember=${s}MiB per_vm=$(( s / (v > 0 ? v : 1) ))MiB avail=${a}G zswap=${z}MiB psi_mem_$p"')
  d=$(ssh $CP "grep -v STEP /tmp/den-$label.log | tail -1 | cut -d'|' -f1,3")
  say "sample $1: $m | $d"
}

ssh $HOST "mkdir -p /etc/ember; printf '%s\n' '$ch_env' > /etc/ember/ch.env; printf '%s\n' '$trim' > /etc/ember/trim.json
echo $zswap > /sys/module/zswap/parameters/enabled; echo zstd > /sys/module/zswap/parameters/compressor; echo 20 > /sys/module/zswap/parameters/max_pool_percent
pkill -f '^ruby /root/trimmer.rb'; cd /root; setsid -f bash -c 'exec ruby /root/trimmer.rb > /root/trimmer.log 2>&1' < /dev/null > /dev/null 2>&1"
say "config: ch.env='$ch_env' trim='$trim' zswap=$zswap count=$count hold=${hold}s"
ssh $CP "cd /tmp; setsid -f bash -c 'DEN_PREFIX=den-$label DEN_MAX=$count exec ./densim > /tmp/den-$label.log 2>&1' < /dev/null > /dev/null 2>&1"

aborted=""
until ssh $CP "grep -q 'STEP started=$count' /tmp/den-$label.log"; do
  sleep 10
  r=$(danger) && { aborted="$r during ramp"; break; }
done
if [ -z "$aborted" ]; then
  say "ramp done: $(ssh $CP "grep 'STEP started=$count' /tmp/den-$label.log | tail -1")"
  for t in $(seq 60 60 $hold); do
    for i in 1 2 3 4 5 6; do sleep 10; r=$(danger) && { aborted="$r during hold"; break 2; }; done
    sample "${t}s"
  done
fi
[ -n "$aborted" ] && { say "ABORTED: $aborted"; sample abort; }
p99s=$(ssh $CP "grep -v STEP /tmp/den-$label.log | tail -$(( hold / 10 )) | grep -o 'p99 [0-9.]*[mµ]*s' | awk '{print \$2}' | tr '\n' ' '")
say "hold window p99s: $p99s"
last=$(grep "sample ${hold}s" $log | tail -1)
say "RESULT $label: ${last:-aborted: $aborted}"
stop_sim
ssh $HOST "pkill -f '^ruby /root/trimmer.rb'; echo N > /sys/module/zswap/parameters/enabled; rm -f /etc/ember/ch.env /etc/ember/trim.json"
ssh $CP "cd ~/ubicloud; ~/.local/bin/mise exec -- ruby -e 'require \"./loader\"; t = PostgresEmber.where(Sequel.like(:host_label, \"den-%\")); n = t.count; t.each { it.ember.incr_destroy }; d = Time.now + 900; sleep 5 while PostgresEmber.where(Sequel.like(:host_label, \"den-%\")).count > 0 && Time.now < d; puts \"deleted #{n} density databases\"' 2>/dev/null | tail -1" | tee -a $log
until [ "$(ssh $HOST 'pgrep -fc "cloud-hypervisor.*emslot"')" -le 3 ]; do sleep 10; done
sleep 30
say "cleaned up"
