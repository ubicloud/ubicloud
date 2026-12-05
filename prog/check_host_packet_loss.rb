# frozen_string_literal: true

class Prog::CheckHostPacketLoss < Prog::Base
  SENT_QUERY = "host_packet_loss_probe_sent_total - (host_packet_loss_probe_sent_total offset 1h)"
  LOST_QUERY = "host_packet_loss_probe_lost_total - (host_packet_loss_probe_lost_total offset 1h)"
  MIN_PAIR_SENT = 5000
  PAGE_LOSS = 0.001
  RESOLVE_LOSS = 0.0005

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

    sent = counts_by_pair(client, SENT_QUERY)
    lost = counts_by_pair(client, LOST_QUERY)

    sent.filter_map do |(src, dst), sent_value|
      lost_value = lost[[src, dst]]
      [src, dst, sent_value, lost_value] if sent_value >= MIN_PAIR_SENT && lost_value && lost_value >= 0
    end
  rescue VictoriaMetrics::ClientError => e
    Clog.emit("host packet loss check could not query metrics", Util.exception_to_hash(e))
    nil
  end

  def counts_by_pair(client, query)
    client.query(query:).to_h do |result|
      [[result["labels"]["ubicloud_resource_id"], result["labels"]["peer"]], Float(result["value"][1])]
    end
  end

  def reconcile_peers
    desired = VmHost.packet_loss_probe_assignments
    stale = VmHost.exclude(packet_loss_probe_peer_ids: nil).select_map([:id, :packet_loss_probe_peer_ids]).filter_map do |id, peer_ids|
      id if peer_ids.to_a != desired.fetch(id, [])
    end
    stale -= Semaphore.where(strand_id: stale, name: "enable_packet_loss_probe").select_map(:strand_id)
    VmHost.incr_enable_packet_loss_probe(stale) unless stale.empty?
  end

  def update_pages(pairs)
    partners = Hash.new { |hosts, host| hosts[host] = Hash.new { |peers, peer| peers[peer] = [0.0, 0.0] } }
    pairs.each do |src, dst, sent, lost|
      partners[src][dst][0] += lost
      partners[src][dst][1] += sent
      partners[dst][src][0] += lost
      partners[dst][src][1] += sent
    end

    groups = VmHost.exclude(packet_loss_probe_peer_ids: nil).exclude(id: Strand.where(label: VmHost::DOWN_STRAND_LABELS).select(:id)).select(:id, :location_id, :data_center, :packet_loss_probe_peer_ids).all.group_by { [it.location_id, it.data_center] }
    pages = Page.active.where(Sequel.like(:tag, "HostPacketLoss-%")).to_hash(:tag)
    names = Location.where(id: groups.keys.map(&:first)).to_hash(:id, :display_name)
    affected = 0

    groups.each do |(location_id, data_center), hosts|
      tag = Page.generate_tag(["HostPacketLoss", location_id, data_center])
      page = pages.delete(tag)
      listed = (page && !page.resolve_set?(cached: false)) ? page.details["hosts"].to_h { [it["ubid"], it] } : {}

      entries = hosts.filter_map do |host|
        prev = listed[host.ubid]
        estimate = loss_estimate(partners[host.ubid].values, host.packet_loss_probe_peer_ids.size.clamp(1, 2))
        threshold = prev ? RESOLVE_LOSS : PAGE_LOSS
        next unless estimate ? estimate >= threshold : prev

        {
          "ubid" => host.ubid,
          "loss_percent" => estimate ? (estimate * 100).round(3) : prev["loss_percent"],
          "since" => prev ? prev["since"] : Time.now.utc.iso8601,
        }
      end.sort_by { -it["loss_percent"] }

      affected += entries.size

      if entries.empty?
        page&.incr_resolve
      else
        summary = "Packet loss on #{entries.size} of #{hosts.size} hosts in #{[names[location_id], data_center].compact.join(" ")}, worst #{entries.first["ubid"]} at #{entries.first["loss_percent"]}%"
        Prog::PageNexus.assemble(summary, ["HostPacketLoss", location_id, data_center], [], resource_id: location_id, severity: "warning", extra_data: {"hosts" => entries})
      end
    end

    pages.each_value(&:incr_resolve)

    Clog.emit("host packet loss check", {host_packet_loss_check: {pairs: pairs.size, hosts: groups.values.sum(&:size), affected:}})
  end

  def loss_estimate(partner_counts, needed)
    return if partner_counts.size < needed

    counts = partner_counts.sort_by { |lost, sent| lost / sent }.first((partner_counts.size + 1) / 2)
    counts.sum(&:first) / counts.sum(&:last)
  end
end
