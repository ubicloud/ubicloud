#!/bin/bash
# Experiment only: fill the pool, then run the simulation, stopping everything if the host gets tight.
CP=ubi@148.251.36.81; HOST=root@78.46.102.116
stop_all() { ssh $CP 'for p in $(pgrep -f "^/home/ubi/.local/share/mise/installs/ruby/[^ ]*/bin/ruby /tmp/filler") $(pgrep -x sim); do kill $p; done'; }
check_host() {
  line=$(timeout 40 ssh -o ConnectTimeout=20 $HOST 'tail -1 /root/sampler.log; awk "/full/ {print \$2}" /proc/pressure/memory' 2>/dev/null) || { echo "host unreachable $(date +%T)"; return 1; }
  avail=$(echo "$line" | grep -o "avail=[0-9]*" | cut -d= -f2); full=$(echo "$line" | tail -1 | cut -d= -f2 | cut -d. -f1)
  [ -n "$avail" ] && [ "$avail" -lt 20 ] && { echo "avail ${avail}G $(date +%T)"; return 1; }
  [ -n "$full" ] && [ "$full" -ge 10 ] && { echo "memory pressure full=${full}% $(date +%T)"; return 1; }
  return 0
}
ssh $CP 'cd ~/ubicloud; : > /tmp/filler.log; setsid -f bash -c "exec ~/.local/bin/mise exec -- ruby /tmp/filler.rb 1000 16 > /tmp/filler.log 2>&1" < /dev/null > /dev/null 2>&1'
until [ "$(ssh $CP 'grep "held=" /tmp/filler.log | tail -1' | grep -o "held=[0-9]*" | cut -d= -f2)" -ge 995 ] 2>/dev/null; do
  check_host || { stop_all; exit 1; }; sleep 15
done
echo "pool full $(date +%T)"
ssh $CP 'cd /tmp; setsid -f bash -c "SIM_SECONDS=600 SIM_BASE=1 SIM_BURSTS=120:30:25,420:30:25 exec ./sim > /tmp/sim7.log 2>&1" < /dev/null > /dev/null 2>&1'
sleep 5
while ssh $CP 'pgrep -x sim >/dev/null'; do check_host || { stop_all; echo stopped; break; }; sleep 15; done
stop_all; echo "sim ended $(date +%T)"
