#!/bin/bash
# Experiment only: one closely watched memory-cap run.
#   run_cap.sh LABEL TRIM_JSON ZSWAP(Y|N) [COUNT] [HOLD_SECONDS] [HOST_SETUP]
# Starts capmon on the host and guest probes on the control plane next to the
# density simulator, samples every minute, aborts on real danger or when the
# run stops making progress, and collects every log under /tmp/cap/LABEL.
label=$1; trim=$2; zswap=$3; count=${4:-100}; hold=${5:-360}; setup=${6:-true}
CP=ubi@148.251.36.81; HOST=root@78.46.102.116
out=/tmp/cap/$label; mkdir -p $out; log=$out/run.log; : > $log
say() { echo "$(date -u +%T) $*" | tee -a $log; }
started_at=$(date -u +"%Y-%m-%d %H:%M:%S")
deadline=$(( $(date +%s) + 2400 ))
check() {
  local h a f age
  h=$(timeout 30 ssh $HOST 'tail -1 /root/sampler.log; awk "/full/ {print \$2}" /proc/pressure/memory' 2>/dev/null) || { echo "host unreachable"; return 0; }
  a=$(echo "$h" | grep -o "avail=[0-9]*" | cut -d= -f2); f=$(echo "$h" | tail -1 | cut -d= -f2)
  [ -n "$a" ] && [ "$a" -lt 15 ] && { echo "host available ${a}G"; return 0; }
  awk -v f="$f" 'BEGIN {exit !(f >= 50)}' && { echo "host memory stall ${f}%"; return 0; }
  age=$(ssh $CP "echo \$(( \$(date +%s) - \$(stat -c %Y /tmp/den-$label.log) ))")
  [ "${age:-0}" -gt 180 ] && { echo "simulator silent for ${age}s"; return 0; }
  [ $(date +%s) -gt $deadline ] && { echo "run over 40 minutes"; return 0; }
  return 1
}

ssh $HOST "mkdir -p /etc/ember; printf '%s\n' '$trim' > /etc/ember/trim.json; rm -f /etc/ember/ch.env
echo $zswap > /sys/module/zswap/parameters/enabled; echo zstd > /sys/module/zswap/parameters/compressor; echo 20 > /sys/module/zswap/parameters/max_pool_percent
$setup
pkill -f '^ruby /root/trimmer.rb'; pkill -f '^ruby /root/capmon.rb'; cd /root
setsid -f bash -c 'exec ruby /root/trimmer.rb > /root/trimmer.log 2>&1' < /dev/null > /dev/null 2>&1
setsid -f bash -c 'exec ruby /root/capmon.rb > /root/capmon.log 2>&1' < /dev/null > /dev/null 2>&1"
say "config: trim='$trim' zswap=$zswap count=$count hold=${hold}s setup='$setup'"
ssh $CP "cd /tmp; setsid -f bash -c 'DEN_PREFIX=den-$label DEN_MAX=$count exec ./densim > /tmp/den-$label.log 2>&1' < /dev/null > /dev/null 2>&1
cd ~/ubicloud; setsid -f bash -c 'exec ~/.local/bin/mise exec -- bundle exec ruby /tmp/probe.rb $label 4 > /tmp/probe-$label.log 2>&1' < /dev/null > /dev/null 2>&1"

aborted=""
until ssh $CP "grep -q 'STEP started=$count' /tmp/den-$label.log"; do
  sleep 15; r=$(check) && { aborted="$r during ramp"; break; }
done
if [ -z "$aborted" ]; then
  say "ramp done"
  for t in $(seq 60 60 $hold); do
    for i in 1 2 3 4; do sleep 15; r=$(check) && { aborted="$r during hold"; break 2; }; done
    say "sample ${t}s: $(ssh $HOST 'tail -1 /root/capmon.log' | cut -c10-) | $(ssh $CP "grep -v STEP /tmp/den-$label.log | tail -1 | cut -d'|' -f1,3")"
  done
fi
[ -n "$aborted" ] && say "ABORTED: $aborted"
ssh $CP "pkill -TERM -x densim; pkill -f 'ruby /tmp/probe.rb'"
scp -q $HOST:/root/capmon.log $out/capmon.log; scp -q $HOST:/root/trimmer.log $out/trimmer.log
scp -q $CP:/tmp/den-$label.log $out/densim.log; scp -q $CP:/tmp/probe-$label.log $out/probe.log
ssh $HOST "journalctl -k --since '$started_at' --no-pager" > $out/kernel.log
p99s=$(grep -v STEP $out/densim.log | tail -$(( hold / 10 )) | grep -o 'p99 [0-9.]*[mµ]*s' | awk '{print $2}' | tr '\n' ' ')
say "hold p99s: $p99s"
say "kernel: $(grep -ciE 'oom|killed process|blocked for|hung' $out/kernel.log) oom/hung lines; probe errors: $(grep -c ERROR $out/probe.log); neighbour table: $(ssh $HOST "ip -s -6 ntable show name ndisc_cache | grep -oE \"entries [0-9]+|table_fulls [0-9]+|res_failed [0-9]+\" | tr \"\\n\" \" \"")"
say "RESULT $label: $(grep 'sample' $log | tail -1 | cut -c10-)"
ssh $HOST "pkill -f '^ruby /root/trimmer.rb'; pkill -f '^ruby /root/capmon.rb'; echo N > /sys/module/zswap/parameters/enabled; rm -f /etc/ember/trim.json"
ssh $CP "cd ~/ubicloud; ~/.local/bin/mise exec -- ruby -e 'require \"./loader\"; t = PostgresEmber.where(Sequel.like(:host_label, \"den-%\") | Sequel.like(:host_label, \"probe-%\")); n = t.count; t.each { it.ember.incr_destroy }; d = Time.now + 900; sleep 5 while PostgresEmber.where(Sequel.like(:host_label, \"den-%\") | Sequel.like(:host_label, \"probe-%\")).count > 0 && Time.now < d; puts \"deleted #{n} databases\"' 2>/dev/null | tail -1" | tee -a $log
until [ "$(ssh $HOST 'pgrep -fc "cloud-hypervisor.*emslot"')" -le 1 ]; do sleep 10; done
sleep 20
say "cleaned up"
