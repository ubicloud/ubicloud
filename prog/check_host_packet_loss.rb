# frozen_string_literal: true

class Prog::CheckHostPacketLoss < Prog::Base
  frame_accessor :recently_down, :listed

  PAGE_HOSTS = 10
  PAGE_UNAFFECTED = 5
  PAGE_LINKS = 12

  label def wait
    pairs = fetch_pairs
    reconcile_peers
    update_pages(pairs) if pairs
    nap 5 * 60
  end

  private

  def fetch_pairs
    client = VictoriaMetricsResource.client_for_project(Config.monitoring_service_project_id)
    unless client
      Clog.emit("host packet loss check skipped because VictoriaMetrics is not configured")
      return
    end

    sent = counts_by_pair(client, delta_query("host_packet_loss_probe_sent_total"))
    lost = counts_by_pair(client, delta_query("host_packet_loss_probe_lost_total"))
    min_pair_sent = Config.host_packet_loss_min_pair_sent_per_hour * Config.host_packet_loss_window_minutes / 60.0

    sent.filter_map do |(src, dst), sent_value|
      lost_value = lost[[src, dst]]
      [src, dst, sent_value, lost_value] if sent_value > 0 && sent_value >= min_pair_sent && lost_value && lost_value >= 0
    end
  rescue VictoriaMetrics::ClientError => e
    Clog.emit("host packet loss check could not query metrics", Util.exception_to_hash(e))
    nil
  end

  def delta_query(metric)
    "#{metric} - (#{metric} offset #{Config.host_packet_loss_window_minutes}m)"
  end

  def counts_by_pair(client, query)
    client.query(query:).to_h do |result|
      [[result["labels"]["ubicloud_resource_id"], result["labels"]["peer"]], Float(result["value"][1])]
    end
  end

  def reconcile_peers
    desired = VmHost.packet_loss_probe_assignments
    stale = VmHost.exclude(packet_loss_probe_peer_ids: nil).exclude(id: Strand.where(label: VmHost::DOWN_STRAND_LABELS).select(:id)).select_map([:id, :packet_loss_probe_peer_ids]).filter_map do |id, peer_ids|
      id if peer_ids.to_a != desired.fetch(id, [])
    end
    stale -= Semaphore.where(strand_id: stale, name: "enable_packet_loss_probe").select_map(:strand_id)
    VmHost.incr_enable_packet_loss_probe(stale.sample(Config.host_packet_loss_reconcile_batch_size)) unless stale.empty?
  end

  def update_pages(pairs)
    page_loss = Config.host_packet_loss_page_percent / 100.0
    resolve_loss = [Config.host_packet_loss_resolve_percent / 100.0, page_loss].min
    now = Time.now
    window = Config.host_packet_loss_window_minutes * 60
    down_ids = VmHost.where(id: Strand.where(label: VmHost::DOWN_STRAND_LABELS).select(:id)).select_map(:id)
    remembered_down = (recently_down || {}).select { |_, value| Time.parse(value) > now - window }
    down_ids.each { |id| remembered_down[UBID.to_ubid(id)] = now.utc.iso8601 }
    self.recently_down = remembered_down
    down_ubids = remembered_down.keys.to_set

    pooled = 0
    partners = Hash.new { |hosts, host| hosts[host] = Hash.new { |peers, peer| peers[peer] = [0.0, 0.0] } }
    pairs.each do |src, dst, sent, lost|
      next if down_ubids.include?(src) || down_ubids.include?(dst)

      pooled += 1
      partners[src][dst][0] += lost
      partners[src][dst][1] += sent
      partners[dst][src][0] += lost
      partners[dst][src][1] += sent
    end

    enrolled = VmHost.exclude(packet_loss_probe_peer_ids: nil).select(:id, :location_id, :data_center, :packet_loss_probe_peer_ids).all
    estimates = enrolled.to_h { |host| [host.ubid, loss_estimate(partners[host.ubid].values, host.packet_loss_probe_peer_ids.size.clamp(1, 2))] }
    data_centers = enrolled.to_h { [it.ubid, it.data_center] }
    groups = enrolled.group_by { [it.location_id, it.data_center] }
    pages = Page.active.where(Sequel.like(:tag, "HostPacketLoss-%")).to_hash(:tag)
    names = Location.where(id: groups.keys.map(&:first)).to_hash(:id, :display_name)
    previously = listed || {}
    remembered = {}

    listings = groups.map do |(location_id, data_center), hosts|
      tag = Page.generate_tag(["HostPacketLoss", location_id, data_center])
      page = pages.delete(tag)
      prevs = (page && !page.resolve_set?(cached: false)) ? previously.fetch(tag, []).to_h { [it["ubid"], it] } : {}

      entries = hosts.filter_map do |host|
        prev = prevs[host.ubid]
        estimate = estimates[host.ubid]
        threshold = prev ? resolve_loss : page_loss
        next unless estimate ? estimate >= threshold : prev

        entry = {
          "ubid" => host.ubid,
          "loss_percent" => estimate ? (estimate * 100).round(3) : prev["loss_percent"],
          "since" => prev ? prev["since"] : Time.now.utc.iso8601,
        }
        entry["unavailable"] = true if down_ids.include?(host.id)
        entry
      end.sort_by { -it["loss_percent"] }

      [tag, page, entries, hosts, location_id, data_center]
    end

    affected = listings.flat_map { |_, _, entries| entries.map { |entry| entry["ubid"] } }.to_set
    lossy = affected.to_h { |ubid| [ubid, partners[ubid].filter_map { |peer, (lost, sent)| peer if lost / sent >= page_loss }] }
    suspects = affected.select { |ubid| lossy[ubid].any? { |peer| !affected.include?(peer) } }.to_set

    listings.each do |tag, page, entries, hosts, location_id, data_center|
      if entries.empty?
        page&.incr_resolve
      else
        unaffected = hosts.select { |host| estimates[host.ubid] && !affected.include?(host.ubid) }.min_by(PAGE_UNAFFECTED) { |host| estimates[host.ubid] }.map { |host| {"ubid" => host.ubid, "loss_percent" => (estimates[host.ubid] * 100).round(3)} }
        host_details = entries.first(PAGE_HOSTS).map do |entry|
          ubid = entry["ubid"]
          links = partners[ubid].sort_by { |_, (lost, sent)| -(lost / sent) }.first(PAGE_LINKS).map { |peer, (lost, sent)| ["#{(lost / sent * 100).round(3)}%", peer, data_centers[peer], ("affected" if affected.include?(peer))].compact.join(" ") }
          detail = entry.merge("probed_links" => links)
          detail["bystander"] = true if !lossy[ubid].empty? && lossy[ubid].all? { |peer| suspects.include?(peer) }
          detail
        end
        summary = "Packet loss on #{entries.size} of #{hosts.size} hosts in #{[names[location_id], data_center].compact.join(" ")}, worst #{entries.first["ubid"]} at #{entries.first["loss_percent"]}%"
        Prog::PageNexus.assemble(summary, ["HostPacketLoss", location_id, data_center], [], resource_id: location_id, severity: "warning", extra_data: {"hosts" => host_details, "unaffected" => unaffected})
        remembered[tag] = entries
      end
    end

    pages.each_value(&:incr_resolve)
    self.listed = remembered

    Clog.emit("host packet loss check", {host_packet_loss_check: {pairs: pooled, hosts: enrolled.size, affected: affected.size}})
  end

  def loss_estimate(partner_counts, needed)
    return if partner_counts.size < needed

    counts = partner_counts.sort_by { |lost, sent| lost / sent }.first((partner_counts.size + 1) / 2)
    counts.sum(&:first) / counts.sum(&:last)
  end
end
