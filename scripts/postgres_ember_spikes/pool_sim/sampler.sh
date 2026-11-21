# Experiment only: the host's slots, memory, swap, pressure and disk writes every 5 s.
disk_w() { awk -v d="$1" '$3==d {print $10}' /proc/diskstats; }
disk_r() { awk -v d="$1" '$3==d {print $6}' /proc/diskstats; }
while true; do
  w0=$(disk_w nvme0n1); w1=$(disk_w nvme1n1); r0=$(disk_r nvme0n1); r1=$(disk_r nvme1n1)
  sleep 5
  w0b=$(disk_w nvme0n1); w1b=$(disk_w nvme1n1); r0b=$(disk_r nvme0n1); r1b=$(disk_r nvme1n1)
  kinds=$(timeout 5 ruby -rjson -e 's = JSON.parse(File.read("/var/lib/ember/state.json")) rescue {}; t = s.values.group_by { |e| e["kind"] }.transform_values(&:size); print "blanks=#{t["blank"].to_i} embers=#{t["ember"].to_i} claiming=#{t["claiming"].to_i}"')
  avail=$(awk '/MemAvailable/ {print int($2/1048576)}' /proc/meminfo)
  swap=$(swapon --show=USED --bytes --noheadings | awk '{s+=$1} END {print int(s/1073741824)}')
  slice=$(( $(cat /sys/fs/cgroup/ember.slice/memory.current) / 1073741824 ))
  mem=$(awk '/^some/ {print $2}' /proc/pressure/memory | cut -d= -f2); memf=$(awk '/^full/ {print $2}' /proc/pressure/memory | cut -d= -f2)
  cpu=$(awk '/^some/ {print $2}' /proc/pressure/cpu | cut -d= -f2); io=$(awk '/^some/ {print $2}' /proc/pressure/io | cut -d= -f2)
  echo "$(date +%T) $kinds vms=$(pgrep -fc 'cloud-hypervisor.*emslot') slice=${slice}G avail=${avail}G swap=${swap}G psi_mem=$mem/$memf psi_cpu=$cpu psi_io=$io load=$(cut -d' ' -f1 /proc/loadavg) MB/s: nvme0 w$(( (w0b-w0)*512/5/1048576 )) r$(( (r0b-r0)*512/5/1048576 )) nvme1 w$(( (w1b-w1)*512/5/1048576 )) r$(( (r1b-r1)*512/5/1048576 ))"
done
