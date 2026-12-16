# frozen_string_literal: true

require_relative "../model/spec_helper"

RSpec.describe Prog::CheckHostPacketLoss do
  subject(:nx) { described_class.new(st) }

  let(:st) { Strand.create(prog: "CheckHostPacketLoss", label: "wait") }
  let(:endpoint) { "http://vm.test:8428" }
  let(:location_id) { Location::HETZNER_FSN1_ID }
  let(:sent_query) { "host_packet_loss_probe_sent_total - (host_packet_loss_probe_sent_total offset 60m)" }
  let(:lost_query) { "host_packet_loss_probe_lost_total - (host_packet_loss_probe_lost_total offset 60m)" }

  def create_host(data_center: "fsn1-dc8", location_id: Location::HETZNER_FSN1_ID, peer_ids: nil)
    host = create_vm_host(location_id:, data_center:, packet_loss_probe_peer_ids: peer_ids ? Sequel.pg_array(peer_ids, :uuid) : nil)
    Strand.create_with_id(host, prog: "Vm::HostNexus", label: "wait")
    host
  end

  def create_ring(count, data_center: "fsn1-dc8", location_id: Location::HETZNER_FSN1_ID)
    hosts = Array.new(count) { create_host(data_center:, location_id:) }
    enroll(hosts)
    hosts
  end

  def enroll(hosts)
    assignments = VmHost.packet_loss_probe_assignments
    hosts.each { |host| host.update(packet_loss_probe_peer_ids: Sequel.pg_array(assignments.fetch(host.id, []), :uuid)) }
  end

  def directed_pairs
    VmHost.packet_loss_probe_assignments.flat_map do |src, peers|
      peers.map { |peer| [UBID.to_ubid(src), UBID.to_ubid(peer)] }
    end
  end

  def stub_query(query, results)
    stub_request(:get, "#{endpoint}/api/v1/query")
      .with(query: {"query" => query})
      .to_return(status: 200, body: {
        "status" => "success",
        "data" => {"resultType" => "vector", "result" => results},
      }.to_json)
  end

  def stub_queries(sent_results, lost_results)
    stub_query(sent_query, sent_results)
    stub_query(lost_query, lost_results)
  end

  def stub_pairs(pairs, lost:, sent: 15000)
    stub_queries(
      pairs.map { |src, dst| vector(src, dst, sent) },
      pairs.filter_map do |src, dst|
        value = lost.call(src, dst)
        vector(src, dst, value) unless value.nil?
      end,
    )
  end

  def vector(src, dst, value)
    {"metric" => {"ubicloud_resource_id" => src, "peer" => dst}, "value" => [1750000000, value.to_s]}
  end

  def open_page(data_center, hosts)
    page = Prog::PageNexus.assemble("packet loss", ["HostPacketLoss", location_id, data_center], [], resource_id: location_id, severity: "warning", extra_data: {"hosts" => hosts}).subject
    refresh_frame(nx, new_values: {"listed" => {page.tag => hosts}})
    page
  end

  def page_for(data_center)
    Page.from_tag_parts("HostPacketLoss", location_id, data_center)
  end

  def entry(host, loss_percent, since)
    {"ubid" => host.ubid, "loss_percent" => loss_percent, "since" => since}
  end

  def listed_hosts(page)
    page.details["hosts"].map { it.slice("ubid", "loss_percent", "since", "unavailable") }
  end

  describe "#wait" do
    context "with a configured window" do
      let(:sent_query) { "host_packet_loss_probe_sent_total - (host_packet_loss_probe_sent_total offset 30m)" }
      let(:lost_query) { "host_packet_loss_probe_lost_total - (host_packet_loss_probe_lost_total offset 30m)" }

      it "builds the delta query from the configured window" do
        expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
        expect(Config).to receive(:host_packet_loss_window_minutes).exactly(4).times.and_return(30)
        a, b = create_ring(2)
        stub_pairs(directed_pairs, lost: ->(_src, _dst) { 30 })

        expect { nx.wait }.to nap(5 * 60)
        expect(page_for("fsn1-dc8").details["hosts"].map { it["ubid"] }).to contain_exactly(a.ubid, b.ubid)
      end

      it "scales the minimum sent probes with the window" do
        expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
        expect(Config).to receive(:host_packet_loss_window_minutes).exactly(4).times.and_return(30)
        expect(Config).to receive(:host_packet_loss_min_pair_sent_per_hour).once.and_return(5000)
        a, b = create_ring(2)
        stub_pairs(directed_pairs, sent: 3000, lost: ->(_src, _dst) { 30 })

        expect { nx.wait }.to nap(5 * 60)
        expect(page_for("fsn1-dc8").details["hosts"].map { it["ubid"] }).to contain_exactly(a.ubid, b.ubid)
      end
    end

    it "does not page when a pair has fewer than 5000 sent probes" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      create_ring(2)
      stub_pairs(directed_pairs, sent: 4999, lost: ->(_src, _dst) { 30 })

      expect { nx.wait }.to nap(5 * 60)
      expect(page_for("fsn1-dc8")).to be_nil
    end

    it "does not page when pairs are below the configured minimum sent probes" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      expect(Config).to receive(:host_packet_loss_min_pair_sent_per_hour).once.and_return(20000)
      a, = create_ring(5)
      stub_pairs(directed_pairs, lost: ->(src, dst) { (src == a.ubid || dst == a.ubid) ? 30 : 3 })

      expect { nx.wait }.to nap(5 * 60)
      expect(page_for("fsn1-dc8")).to be_nil
    end

    it "ignores a pair with zero sent probes even when the minimum is zero" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      expect(Config).to receive(:host_packet_loss_min_pair_sent_per_hour).once.and_return(0)
      create_ring(2)
      stub_pairs(directed_pairs, sent: 0, lost: ->(_src, _dst) { 30 })

      expect { nx.wait }.to nap(5 * 60)
      expect(page_for("fsn1-dc8")).to be_nil
    end

    it "does not page when a pair has a negative lost count" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      create_ring(2)
      stub_pairs(directed_pairs, lost: ->(_src, _dst) { -1 })

      expect { nx.wait }.to nap(5 * 60)
      expect(page_for("fsn1-dc8")).to be_nil
    end

    it "does not page when a pair has no lost row" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      create_ring(2)
      stub_pairs(directed_pairs, lost: ->(_src, _dst) {})

      expect { nx.wait }.to nap(5 * 60)
      expect(page_for("fsn1-dc8")).to be_nil
    end

    it "skips the metric check and still reconciles peers when VictoriaMetrics is not configured" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).once.and_return(nil)
      host = create_host(data_center: "dc1", peer_ids: [VmHost.generate_uuid])
      expect(Clog).to receive(:emit).with("host packet loss check skipped because VictoriaMetrics is not configured").and_call_original

      expect { nx.wait }.to nap(5 * 60)
      expect(host.enable_packet_loss_probe_set?(cached: false)).to be true
    end

    it "emits and leaves pages alone when the metric query fails" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      stub_request(:get, "#{endpoint}/api/v1/query")
        .with(query: {"query" => sent_query})
        .to_return(status: 500)
      page = Prog::PageNexus.assemble("packet loss", ["HostPacketLoss", Location::HETZNER_FSN1_ID], [], resource_id: Location::HETZNER_FSN1_ID, severity: "warning").subject
      expect(Clog).to receive(:emit).with("host packet loss check could not query metrics", hash_including(exception: hash_including(class: "VictoriaMetrics::ClientError"))).and_call_original

      expect { nx.wait }.to nap(5 * 60)
      expect(page.resolve_set?(cached: false)).to be false
    end

    it "does not enqueue a semaphore when the stored peers are current" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      stub_queries([], [])
      h1 = create_host(data_center: "dc1")
      h2 = create_host(data_center: "dc2")
      h1.update(packet_loss_probe_peer_ids: Sequel.pg_array([h2.id], :uuid))
      h2.update(packet_loss_probe_peer_ids: Sequel.pg_array([h1.id], :uuid))

      expect { nx.wait }.to nap(5 * 60)
      expect(Semaphore.where(strand_id: [h1.id, h2.id], name: "enable_packet_loss_probe").count).to eq 0
    end

    it "enqueues one semaphore for a stale host and does not duplicate it" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).exactly(4).times.and_return(endpoint)
      stub_queries([], [])
      current = create_host(data_center: "dc1")
      stale = create_host(data_center: "dc2")
      current.update(packet_loss_probe_peer_ids: Sequel.pg_array([stale.id], :uuid))
      stale.update(packet_loss_probe_peer_ids: Sequel.pg_array([], :uuid))

      expect { nx.wait }.to nap(5 * 60)
      expect { nx.wait }.to nap(5 * 60)
      expect(Semaphore.where(strand_id: stale.id, name: "enable_packet_loss_probe").count).to eq 1
      expect(Semaphore.where(strand_id: current.id, name: "enable_packet_loss_probe").count).to eq 0
    end

    it "enqueues at most the configured number of stale hosts per check" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).exactly(4).times.and_return(endpoint)
      expect(Config).to receive(:host_packet_loss_reconcile_batch_size).twice.and_return(1)
      stub_queries([], [])
      ids = [create_host(data_center: "dc1", peer_ids: []), create_host(data_center: "dc2", peer_ids: [])].map(&:id)

      expect { nx.wait }.to nap(5 * 60)
      expect(Semaphore.where(strand_id: ids, name: "enable_packet_loss_probe").count).to eq 1
      expect { nx.wait }.to nap(5 * 60)
      expect(Semaphore.where(strand_id: ids, name: "enable_packet_loss_probe").select_map(:strand_id)).to match_array(ids)
    end

    it "does not enqueue a semaphore for a stale host in a down label" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      stub_queries([], [])
      host = create_host(data_center: "dc1", peer_ids: [VmHost.generate_uuid])
      Strand[host.id].update(label: "unavailable")

      expect { nx.wait }.to nap(5 * 60)
      expect(host.enable_packet_loss_probe_set?(cached: false)).to be false
    end

    it "never enqueues a semaphore for a host that is not enrolled" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      stub_queries([], [])
      host = create_host(data_center: "dc1")

      expect { nx.wait }.to nap(5 * 60)
      expect(host.enable_packet_loss_probe_set?(cached: false)).to be false
    end

    it "creates no page when every measured pair is clean and logs the counts" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      create_ring(5)
      stub_pairs(directed_pairs, lost: ->(_src, _dst) { 3 })
      expect(Clog).to receive(:emit).with("host packet loss check", {host_packet_loss_check: {pairs: 20, hosts: 5, affected: 0}}).and_call_original

      expect { nx.wait }.to nap(5 * 60)
      expect(Page.active.where(Sequel.like(:tag, "HostPacketLoss-%")).count).to eq 0
    end

    it "pages once for a host whose pairs all lose packets" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      a, = create_ring(5)
      stub_pairs(directed_pairs, lost: ->(src, dst) { (src == a.ubid || dst == a.ubid) ? 30 : 3 })
      expect(Clog).to receive(:emit).with("host packet loss check", {host_packet_loss_check: {pairs: 20, hosts: 5, affected: 1}}).and_call_original

      expect { nx.wait }.to nap(5 * 60)
      page = page_for("fsn1-dc8")
      expect(Page.active.where(Sequel.like(:tag, "HostPacketLoss-%")).count).to eq 1
      expect(page.tag).to eq "HostPacketLoss-#{location_id}-fsn1-dc8"
      expect(page.severity).to eq "warning"
      expect(page.resource_id).to eq location_id
      expect(page.summary).to eq "Packet loss on 1 of 5 hosts in eu-central-h1 fsn1-dc8, worst #{a.ubid} at 0.2%"
      entries = page.details["hosts"]
      expect(entries.size).to eq 1
      expect(entries.first["ubid"]).to eq a.ubid
      expect(entries.first["loss_percent"]).to eq 0.2
      expect(Time.parse(entries.first["since"])).to be_within(5).of(Time.now)
      expect(nx.listed.keys).to eq ["HostPacketLoss-#{location_id}-fsn1-dc8"]
      expect(nx.listed.fetch("HostPacketLoss-#{location_id}-fsn1-dc8").map { it["ubid"] }).to eq [a.ubid]
    end

    it "does not page when the host is below the configured page percent" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      expect(Config).to receive(:host_packet_loss_page_percent).once.and_return(0.3)
      a, = create_ring(5)
      stub_pairs(directed_pairs, lost: ->(src, dst) { (src == a.ubid || dst == a.ubid) ? 30 : 3 })

      expect { nx.wait }.to nap(5 * 60)
      expect(page_for("fsn1-dc8")).to be_nil
    end

    it "lists two affected hosts worst first" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      a, b, = create_ring(5)
      stub_pairs(directed_pairs, lost: ->(src, dst) {
        if src == a.ubid || dst == a.ubid
          30
        elsif src == b.ubid || dst == b.ubid
          20
        else
          3
        end
      })

      expect { nx.wait }.to nap(5 * 60)
      page = page_for("fsn1-dc8")
      entries = page.details["hosts"]
      expect(entries.map { it["ubid"] }).to eq [a.ubid, b.ubid]
      expect(entries.map { it["loss_percent"] }).to eq [0.2, 0.133]
      expect(page.summary).to eq "Packet loss on 2 of 5 hosts in eu-central-h1 fsn1-dc8, worst #{a.ubid} at 0.2%"
    end

    it "does not list a host whose cleaner usable partners are clean when one lossy partner and one missing partner remain" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      a, p, q, = create_ring(5)
      missing = [[a.ubid, q.ubid], [q.ubid, a.ubid]]
      stub_pairs(directed_pairs - missing, lost: ->(src, dst) {
        ((src == a.ubid || dst == a.ubid) && (src == p.ubid || dst == p.ubid)) ? 30 : 3
      })

      expect { nx.wait }.to nap(5 * 60)
      expect(page_for("fsn1-dc8")).to be_nil
    end

    it "does not page a three-host group where a host has only one usable partner" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      a, b, c = create_ring(3)
      missing = [[a.ubid, c.ubid], [c.ubid, a.ubid]]
      stub_pairs(directed_pairs - missing, lost: ->(src, dst) {
        ((src == a.ubid || dst == a.ubid) && (src == b.ubid || dst == b.ubid)) ? 30 : 3
      })

      expect { nx.wait }.to nap(5 * 60)
      expect(page_for("fsn1-dc8")).to be_nil
    end

    it "lists both hosts of a two-host group when their pair loses packets" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      a, b = create_ring(2)
      stub_pairs(directed_pairs, lost: ->(_src, _dst) { 30 })

      expect { nx.wait }.to nap(5 * 60)
      page = page_for("fsn1-dc8")
      entries = page.details["hosts"]
      expect(entries.map { it["ubid"] }).to contain_exactly(a.ubid, b.ubid)
      expect(entries.map { it["loss_percent"] }).to eq [0.2, 0.2]
      expect(page.summary).to eq "Packet loss on 2 of 2 hosts in eu-central-h1 fsn1-dc8, worst #{entries.first["ubid"]} at 0.2%"
    end

    it "keeps a listed host that is in a down label" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      a, = create_ring(5)
      Strand[a.id].update(label: "unavailable")
      since = (Time.now.utc - 3600).iso8601
      page = open_page("fsn1-dc8", [entry(a, 0.2, since)])
      stub_pairs(directed_pairs, lost: ->(src, dst) { (src == a.ubid || dst == a.ubid) ? 30 : 3 })

      expect { nx.wait }.to nap(5 * 60)
      page.reload
      expect(page.resolve_set?(cached: false)).to be false
      expect(listed_hosts(page)).to eq [entry(a, 0.2, since).merge("unavailable" => true)]
    end

    it "ignores pairs that touch a host in a down label" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      _, b = create_ring(2)
      Strand[b.id].update(label: "unavailable")
      stub_pairs(directed_pairs, lost: ->(_src, _dst) { 30 })
      expect(Clog).to receive(:emit).with("host packet loss check", {host_packet_loss_check: {pairs: 0, hosts: 2, affected: 0}}).and_call_original

      expect { nx.wait }.to nap(5 * 60)
      expect(page_for("fsn1-dc8")).to be_nil
    end

    it "ignores a pair to an unenrolled host in a down label" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      a = create_host(data_center: "fsn1-dc8")
      b = create_host(data_center: "fsn1-dc8")
      enroll([a])
      Strand[b.id].update(label: "unavailable")
      stub_pairs([[a.ubid, b.ubid]], lost: ->(_src, _dst) { 30 })

      expect { nx.wait }.to nap(5 * 60)
      expect(page_for("fsn1-dc8")).to be_nil
    end

    it "keeps ignoring pairs to a host that was recently down" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      _, b = create_ring(2)
      recent = (Time.now - 600).utc.iso8601
      refresh_frame(nx, new_values: {"recently_down" => {b.ubid => recent}})
      stub_pairs(directed_pairs, lost: ->(_src, _dst) { 30 })

      expect { nx.wait }.to nap(5 * 60)
      expect(page_for("fsn1-dc8")).to be_nil
      expect(nx.recently_down).to eq({b.ubid => recent})
    end

    it "prunes a down entry older than the window" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      a, b = create_ring(2)
      refresh_frame(nx, new_values: {"recently_down" => {b.ubid => (Time.now - 2 * 60 * 60).utc.iso8601}})
      stub_pairs(directed_pairs, lost: ->(_src, _dst) { 30 })

      expect { nx.wait }.to nap(5 * 60)
      expect(nx.recently_down).to eq({})
      expect(page_for("fsn1-dc8").details["hosts"].map { it["ubid"] }).to contain_exactly(a.ubid, b.ubid)
    end

    it "records a host that is down during the check" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      a, = create_ring(3)
      Strand[a.id].update(label: "unavailable")
      stub_pairs(directed_pairs, lost: ->(_src, _dst) { 3 })

      expect { nx.wait }.to nap(5 * 60)
      expect(Time.parse(nx.recently_down[a.ubid])).to be_within(5).of(Time.now)
    end

    it "keeps a listed host that is only in the recently down memory" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      a, = create_ring(5)
      since = (Time.now.utc - 3600).iso8601
      page = open_page("fsn1-dc8", [entry(a, 0.2, since)])
      refresh_frame(nx, new_values: {"recently_down" => {a.ubid => (Time.now - 600).utc.iso8601}})
      stub_pairs(directed_pairs, lost: ->(src, dst) { (src == a.ubid || dst == a.ubid) ? 30 : 3 })

      expect { nx.wait }.to nap(5 * 60)
      page.reload
      expect(page.resolve_set?(cached: false)).to be false
      expect(listed_hosts(page)).to eq [entry(a, 0.2, since)]
    end

    it "lists only the down host that was already listed" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      a, b, = create_ring(5)
      Strand[a.id].update(label: "unavailable")
      Strand[b.id].update(label: "unavailable")
      since = (Time.now.utc - 3600).iso8601
      page = open_page("fsn1-dc8", [entry(a, 0.2, since)])
      stub_pairs(directed_pairs, lost: ->(src, dst) {
        (src == a.ubid || dst == a.ubid || src == b.ubid || dst == b.ubid) ? 30 : 3
      })

      expect { nx.wait }.to nap(5 * 60)
      page.reload
      expect(listed_hosts(page)).to eq [entry(a, 0.2, since).merge("unavailable" => true)]
      expect(page.resolve_set?(cached: false)).to be false
    end

    it "keeps a listed host above the resolve threshold and preserves its since" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      a, b, = create_ring(3)
      since = (Time.now.utc - 3600).iso8601
      page = open_page("fsn1-dc8", [entry(a, 0.5, since)])
      stub_pairs(directed_pairs, lost: ->(src, dst) {
        if src == a.ubid && dst == b.ubid
          10
        elsif src == b.ubid && dst == a.ubid
          11
        elsif src == a.ubid || dst == a.ubid
          30
        else
          3
        end
      })

      expect { nx.wait }.to nap(5 * 60)
      page.reload
      entries = page.details["hosts"]
      expect(entries.map { it["ubid"] }).to eq [a.ubid]
      expect(entries.first["loss_percent"]).to eq 0.07
      expect(entries.first["since"]).to eq since
      expect(page.resolve_set?(cached: false)).to be false
    end

    it "does not page a host at 0.07 percent when no page is open" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      a, b, = create_ring(3)
      stub_pairs(directed_pairs, lost: ->(src, dst) {
        if src == a.ubid && dst == b.ubid
          10
        elsif src == b.ubid && dst == a.ubid
          11
        elsif src == a.ubid || dst == a.ubid
          30
        else
          3
        end
      })

      expect { nx.wait }.to nap(5 * 60)
      expect(page_for("fsn1-dc8")).to be_nil
    end

    it "resolves a page when the listed host drops below the resolve threshold" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      a, c, = create_ring(3)
      page = open_page("fsn1-dc8", [entry(a, 0.2, Time.now.utc.iso8601)])
      stub_pairs(directed_pairs, lost: ->(src, dst) {
        ((src == a.ubid || dst == a.ubid) && (src == c.ubid || dst == c.ubid)) ? 30 : 3
      })

      expect { nx.wait }.to nap(5 * 60)
      expect(page.resolve_set?(cached: false)).to be true
      expect(nx.listed).to eq({})
    end

    it "evaluates the hosts of an open page at the page threshold when the frame has no listing" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      a = create_host(peer_ids: [VmHost.generate_uuid])
      x = create_host
      since = (Time.now.utc - 3600).iso8601
      page = Prog::PageNexus.assemble("packet loss", ["HostPacketLoss", location_id, "fsn1-dc8"], [], resource_id: location_id, severity: "warning", extra_data: {"hosts" => [entry(a, 0.5, since)]}).subject
      stub_pairs([[a.ubid, x.ubid]], lost: ->(_s, _d) { 11 })

      expect { nx.wait }.to nap(5 * 60)
      expect(page.resolve_set?(cached: false)).to be true
    end

    it "resolves a listed host below the configured resolve percent" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      expect(Config).to receive(:host_packet_loss_page_percent).once.and_return(0.3)
      expect(Config).to receive(:host_packet_loss_resolve_percent).once.and_return(0.25)
      a, = create_ring(5)
      page = open_page("fsn1-dc8", [entry(a, 0.2, Time.now.utc.iso8601)])
      stub_pairs(directed_pairs, lost: ->(src, dst) { (src == a.ubid || dst == a.ubid) ? 30 : 3 })

      expect { nx.wait }.to nap(5 * 60)
      expect(page.resolve_set?(cached: false)).to be true
    end

    it "clamps the resolve percent to the page percent" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      expect(Config).to receive(:host_packet_loss_resolve_percent).once.and_return(0.3)
      a, = create_ring(5)
      since = (Time.now.utc - 3600).iso8601
      page = open_page("fsn1-dc8", [entry(a, 0.2, since)])
      stub_pairs(directed_pairs, lost: ->(src, dst) { (src == a.ubid || dst == a.ubid) ? 30 : 3 })

      expect { nx.wait }.to nap(5 * 60)
      page.reload
      expect(page.resolve_set?(cached: false)).to be false
      expect(listed_hosts(page)).to eq [entry(a, 0.2, since)]
    end

    it "keeps a listed host with no usable pairs unchanged" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      a, b, c = create_ring(3)
      since = (Time.now.utc - 3600).iso8601
      page = open_page("fsn1-dc8", [entry(a, 0.3, since)])
      missing = [[a.ubid, b.ubid], [b.ubid, a.ubid], [a.ubid, c.ubid], [c.ubid, a.ubid]]
      stub_pairs(directed_pairs - missing, lost: ->(_src, _dst) { 3 })

      expect { nx.wait }.to nap(5 * 60)
      page.reload
      expect(listed_hosts(page)).to eq [entry(a, 0.3, since)]
      expect(page.details["hosts"].first["probed_links"]).to eq []
      expect(page.details["hosts"].first).not_to have_key("bystander")
      expect(page.resolve_set?(cached: false)).to be false
    end

    it "does not reassemble a page that already has a queued resolve" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      a, b, c = create_ring(3)
      page = open_page("fsn1-dc8", [entry(a, 0.3, Time.now.utc.iso8601)])
      page.incr_resolve
      details = page.details
      missing = [[a.ubid, b.ubid], [b.ubid, a.ubid], [a.ubid, c.ubid], [c.ubid, a.ubid]]
      stub_pairs(directed_pairs - missing, lost: ->(_src, _dst) { 3 })

      expect { nx.wait }.to nap(5 * 60)
      page.reload
      expect(page.resolve_set?(cached: false)).to be true
      expect(page.details).to eq details
    end

    it "reassembles a page with a queued resolve when a host recurs" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      a, = create_ring(3)
      since = (Time.now.utc - 3600).iso8601
      page = open_page("fsn1-dc8", [entry(a, 0.3, since)])
      page.incr_resolve
      stub_pairs(directed_pairs, lost: ->(src, dst) { (src == a.ubid || dst == a.ubid) ? 30 : 3 })

      expect { nx.wait }.to nap(5 * 60)
      page.reload
      expect(page.resolve_set?(cached: false)).to be false
      entries = page.details["hosts"]
      expect(entries.size).to eq 1
      expect(entries.first["ubid"]).to eq a.ubid
      expect(entries.first["loss_percent"]).to eq 0.2
      expect(Time.parse(entries.first["since"])).to be_within(5).of(Time.now)
    end

    it "does not list a host that is not enrolled but appears as a peer" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      a = create_host(data_center: "fsn1-dc8")
      b = create_host(data_center: "fsn1-dc8")
      enroll([a])
      stub_pairs([[a.ubid, b.ubid]], lost: ->(_src, _dst) { 30 })

      expect { nx.wait }.to nap(5 * 60)
      expect(page_for("fsn1-dc8").details["hosts"].map { it["ubid"] }).to eq [a.ubid]
      expect(page_for("fsn1-dc8").details["hosts"].first["probed_links"]).to eq ["0.2% #{b.ubid}"]
    end

    it "lists the unaffected hosts of the data center with their loss" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      a = create_host(peer_ids: [VmHost.generate_uuid])
      c = create_host(peer_ids: [VmHost.generate_uuid, VmHost.generate_uuid])
      d = create_host(peer_ids: [VmHost.generate_uuid])
      create_host(peer_ids: [VmHost.generate_uuid])
      stub_pairs([[a.ubid, c.ubid], [c.ubid, d.ubid]], lost: ->(src, _dst) { (src == a.ubid) ? 30 : 3 })

      expect { nx.wait }.to nap(5 * 60)
      page = page_for("fsn1-dc8")
      expect(page.summary).to eq "Packet loss on 1 of 4 hosts in eu-central-h1 fsn1-dc8, worst #{a.ubid} at 0.2%"
      expect(page.details["hosts"].map { it["ubid"] }).to eq [a.ubid]
      expect(page.details["unaffected"]).to contain_exactly({"ubid" => c.ubid, "loss_percent" => 0.02}, {"ubid" => d.ubid, "loss_percent" => 0.02})
    end

    it "shows at most 10 affected hosts and remembers all of them" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      x = create_host
      b = Array.new(11) { create_host(peer_ids: [VmHost.generate_uuid]) }
      losses = b.each_with_index.to_h { |host, index| [host.ubid, 30 + index] }
      stub_pairs(losses.keys.map { |ubid| [ubid, x.ubid] }, lost: ->(src, _dst) { losses.fetch(src) })

      expect { nx.wait }.to nap(5 * 60)
      page = page_for("fsn1-dc8")
      expect(page.details["hosts"].map { it["ubid"] }).to eq b.last(10).reverse.map(&:ubid)
      expect(page.summary).to eq "Packet loss on 11 of 11 hosts in eu-central-h1 fsn1-dc8, worst #{b[10].ubid} at 0.267%"
      expect(nx.listed["HostPacketLoss-#{location_id}-fsn1-dc8"].size).to eq 11
      expect(page.details["unaffected"]).to eq []
    end

    it "shows the 5 cleanest unaffected hosts" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      x = create_host
      a = create_host(peer_ids: [VmHost.generate_uuid])
      c = Array.new(6) { create_host(peer_ids: [VmHost.generate_uuid]) }
      losses = c.each_with_index.to_h { |host, index| [host.ubid, 3 + index] }
      stub_pairs([[a.ubid, x.ubid], *losses.keys.map { |ubid| [ubid, x.ubid] }], lost: ->(src, _dst) { (src == a.ubid) ? 30 : losses.fetch(src) })

      expect { nx.wait }.to nap(5 * 60)
      unaffected = page_for("fsn1-dc8").details["unaffected"]
      expect(unaffected.map { it["ubid"] }).to eq c.first(5).map(&:ubid)
      expect(unaffected.map { it["loss_percent"] }).to eq [0.02, 0.027, 0.033, 0.04, 0.047]
    end

    it "lists probed links lossiest first and marks a bystander" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      peer_ids = [VmHost.generate_uuid, VmHost.generate_uuid]
      b1 = create_host(data_center: "fsn1-dc19", peer_ids:)
      b2 = create_host(data_center: "fsn1-dc19", peer_ids:)
      c1 = create_host(data_center: "fsn1-dc19", peer_ids:)
      c2 = create_host(data_center: "fsn1-dc19", peer_ids:)
      x = create_host(data_center: "fsn1-dc19", peer_ids:)
      y = create_host(data_center: "fsn1-dc18", peer_ids:)
      losses = {
        [b1.ubid, c1.ubid] => 45,
        [b1.ubid, b2.ubid] => 30,
        [y.ubid, b1.ubid] => 60,
        [b2.ubid, c2.ubid] => 36,
        [y.ubid, b2.ubid] => 18,
      }
      pairs = [[b1.ubid, c1.ubid], [b1.ubid, b2.ubid], [y.ubid, b1.ubid], [b2.ubid, c2.ubid], [y.ubid, b2.ubid], [c1.ubid, c2.ubid], [c1.ubid, x.ubid], [c2.ubid, x.ubid]]
      stub_pairs(pairs, lost: ->(src, dst) { losses.fetch([src, dst], 3) })

      expect { nx.wait }.to nap(5 * 60)
      dc19 = page_for("fsn1-dc19")
      entries = dc19.details["hosts"]
      expect(dc19.summary).to eq "Packet loss on 2 of 5 hosts in eu-central-h1 fsn1-dc19, worst #{b1.ubid} at 0.25%"
      expect(entries.map { it["ubid"] }).to eq [b1.ubid, b2.ubid]
      expect(entries.map { it["loss_percent"] }).to eq [0.25, 0.16]
      expect(entries.first["probed_links"]).to eq ["0.4% #{y.ubid} fsn1-dc18 affected", "0.3% #{c1.ubid} fsn1-dc19", "0.2% #{b2.ubid} fsn1-dc19 affected"]
      expect(entries.last["probed_links"]).to eq ["0.24% #{c2.ubid} fsn1-dc19", "0.2% #{b1.ubid} fsn1-dc19 affected", "0.12% #{y.ubid} fsn1-dc18 affected"]
      expect(entries.flat_map(&:keys)).not_to include("bystander")
      expect(dc19.details["unaffected"].map { it["ubid"] }).to contain_exactly(c1.ubid, c2.ubid, x.ubid)
      dc18 = page_for("fsn1-dc18")
      expect(dc18.summary).to eq "Packet loss on 1 of 1 hosts in eu-central-h1 fsn1-dc18, worst #{y.ubid} at 0.12%"
      y_entry = dc18.details["hosts"].first
      expect(y_entry["bystander"]).to be true
      expect(y_entry["probed_links"]).to eq ["0.4% #{b1.ubid} fsn1-dc19 affected", "0.12% #{b2.ubid} fsn1-dc19 affected"]
      expect(dc18.details["unaffected"]).to eq []
      expect(nx.listed["HostPacketLoss-#{location_id}-fsn1-dc19"].map(&:keys).uniq).to eq [%w[ubid loss_percent since]]
      expect(dc19.details["hosts"].flat_map(&:keys).uniq - %w[ubid loss_percent since probed_links bystander]).to be_empty
      expect(dc19.details.keys).to contain_exactly("hosts", "unaffected", "related_resources")
    end

    it "marks no bystander when the loss is between two data centers" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      peer_ids = [VmHost.generate_uuid, VmHost.generate_uuid]
      a1 = create_host(data_center: "fsn1-dc8", peer_ids:)
      a2 = create_host(data_center: "fsn1-dc8", peer_ids:)
      b1 = create_host(data_center: "fsn1-dc9", peer_ids:)
      b2 = create_host(data_center: "fsn1-dc9", peer_ids:)
      cross = [[a1.ubid, b1.ubid], [a1.ubid, b2.ubid], [a2.ubid, b1.ubid], [a2.ubid, b2.ubid]]
      stub_pairs(cross + [[a1.ubid, a2.ubid], [b1.ubid, b2.ubid]], lost: ->(src, dst) { cross.include?([src, dst]) ? 30 : 3 })

      expect { nx.wait }.to nap(5 * 60)
      entries = [*page_for("fsn1-dc8").details["hosts"], *page_for("fsn1-dc9").details["hosts"]]
      expect(entries.map { it["loss_percent"] }).to eq [0.11, 0.11, 0.11, 0.11]
      expect(entries.flat_map(&:keys)).not_to include("bystander")
      a1_entry = page_for("fsn1-dc8").details["hosts"].find { |entry| entry["ubid"] == a1.ubid }
      expect(a1_entry["probed_links"].last).to eq "0.02% #{a2.ubid} fsn1-dc8 affected"
      expect(a1_entry["probed_links"].first(2)).to contain_exactly("0.2% #{b1.ubid} fsn1-dc9 affected", "0.2% #{b2.ubid} fsn1-dc9 affected")
    end

    it "shows at most 12 probed links" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      a = create_host(peer_ids: [VmHost.generate_uuid])
      peers = Array.new(13) { VmHost.generate_ubid.to_s }
      losses = peers.each_with_index.to_h { |peer, index| [peer, 30 + index] }
      stub_pairs(peers.map { |peer| [a.ubid, peer] }, lost: ->(_src, dst) { losses.fetch(dst) })

      expect { nx.wait }.to nap(5 * 60)
      links = page_for("fsn1-dc8").details["hosts"].first["probed_links"]
      expect(links.size).to eq 12
      expect(links.first).to eq "0.28% #{peers[12]}"
      expect(links.select { |link| link.include?(peers[0]) }).to be_empty
    end

    it "pages only the affected data center of a location" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      a = create_host(data_center: "fsn1-dc8")
      dc9 = Array.new(3) { create_host(data_center: "fsn1-dc9") }
      enroll([a, *dc9])
      stub_pairs(directed_pairs, lost: ->(src, dst) { (src == a.ubid || dst == a.ubid) ? 30 : 3 })

      expect { nx.wait }.to nap(5 * 60)
      expect(page_for("fsn1-dc8")).not_to be_nil
      expect(page_for("fsn1-dc9")).to be_nil
      expect(Page.active.where(Sequel.like(:tag, "HostPacketLoss-%")).count).to eq 1
    end

    it "pages both affected data centers of a location separately" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      a = create_host(data_center: "fsn1-dc8")
      b = create_host(data_center: "fsn1-dc9")
      enroll([a, b])
      stub_pairs(directed_pairs, lost: ->(_src, _dst) { 30 })

      expect { nx.wait }.to nap(5 * 60)
      expect(page_for("fsn1-dc8")).not_to be_nil
      expect(page_for("fsn1-dc9")).not_to be_nil
      expect(Page.active.where(Sequel.like(:tag, "HostPacketLoss-%")).count).to eq 2
    end

    it "resolves an open page whose tag matches no host group" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      create_ring(3)
      stub_pairs(directed_pairs, lost: ->(_src, _dst) { 3 })
      page = open_page("gone-dc", [])

      expect { nx.wait }.to nap(5 * 60)
      expect(page.resolve_set?(cached: false)).to be true
    end

    it "groups hosts without a data center on one page whose tag ends in a dash" do
      expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return(endpoint)
      a = create_host(data_center: nil)
      b = create_host(data_center: nil)
      c = create_host(data_center: nil)
      enroll([a, b, c])
      stub_pairs(directed_pairs, lost: ->(src, dst) { (src == a.ubid || dst == a.ubid) ? 30 : 3 })

      expect { nx.wait }.to nap(5 * 60)
      page = Page.active.first(tag: "HostPacketLoss-#{location_id}-")
      expect(page.summary).to eq "Packet loss on 1 of 3 hosts in eu-central-h1, worst #{a.ubid} at 0.2%"
      expect(page.details["hosts"].map { it["ubid"] }).to eq [a.ubid]
    end
  end
end
