# frozen_string_literal: true

require_relative "../model/spec_helper"

RSpec.describe Prog::UnpaidInvoiceSuspension do
  subject(:prog) { described_class.new(Strand.create_with_id(invoice, prog: "UnpaidInvoiceSuspension", label: "wait_final_reminder")) }

  let(:project) { Project.create(name: "test") }
  let(:invoice) do
    Invoice.create(project_id: project.id, invoice_number: "2611-test", begin_time: Time.utc(2026, 11), end_time: Time.utc(2026, 12),
      content: {cost: 10, subtotal: 10, credit: 0, discount: 0, resources: [], billing_info: {name: "ACME", email: "billing@example.com", country: "NL"}, final_reminder_deadline: Time.utc(2026, 12, 5, 10)})
  end

  describe ".assemble" do
    it "sends the 48 hour reminder and starts waiting for its deadline" do
      expect(Time).to receive(:now).and_return(Time.utc(2026, 12, 1, 8)).at_least(:once)
      strand = described_class.assemble(invoice)
      expect(strand.label).to eq "wait_final_reminder"
      expect(strand.id).to eq invoice.id
      expect(invoice.reload.content["final_reminder_deadline"]).to eq "2026-12-03 08:00:00 UTC"
      expect(Mail::TestMailer.deliveries.first.subject).to eq "Final Notice: Pay Within 48 Hours to Prevent Account Suspension"
    end

    it "refuses a second suspension for the same invoice before sending another reminder" do
      described_class.assemble(invoice)
      expect { described_class.assemble(invoice) }.to raise_error(Sequel::UniqueConstraintViolation, "PG::UniqueViolation: ERROR:  duplicate key value violates unique constraint \"strand_pkey\"\nDETAIL:  Key (id)=(#{invoice.id}) already exists.\n")
      expect(Mail::TestMailer.deliveries.length).to eq 1
    end
  end

  describe "#before_run" do
    it "pops when the invoice is no longer unpaid" do
      invoice.update(status: "paid")
      expect { prog.before_run }.to exit({"msg" => "invoice is no longer unpaid"})
    end

    it "continues while the invoice is unpaid" do
      expect(prog.before_run).to be_nil
    end
  end

  describe "#wait_final_reminder" do
    it "naps for 6 hours while the deadline is further away" do
      expect(Time).to receive(:now).and_return(Time.utc(2026, 12, 4, 10, 30)).at_least(:once)
      expect { prog.wait_final_reminder }.to nap(6 * 60 * 60)
    end

    it "naps until the deadline when it is less than 6 hours away" do
      expect(Time).to receive(:now).and_return(Time.utc(2026, 12, 5, 9)).at_least(:once)
      expect { prog.wait_final_reminder }.to nap(60 * 60)
    end

    it "sends the 24 hour reminder once the deadline passes" do
      expect(Time).to receive(:now).and_return(Time.utc(2026, 12, 5, 10)).at_least(:once)
      expect { prog.wait_final_reminder }.to hop("wait_last_reminder", nap: 6 * 60 * 60)
      expect(invoice.reload.content["final_reminder_deadline"]).to eq "2026-12-06 10:00:00 UTC"
      expect(Mail::TestMailer.deliveries.first.subject).to eq "Final Notice: Pay Within 24 Hours to Prevent Account Suspension"
    end
  end

  describe "#wait_last_reminder" do
    it "hops to suspend once the deadline passes" do
      expect(Time).to receive(:now).and_return(Time.utc(2026, 12, 5, 11)).at_least(:once)
      expect { prog.wait_last_reminder }.to hop("suspend")
    end
  end

  describe "#suspend" do
    it "suspends project members and force stops the project's GitHub runners" do
      now = Time.utc(2026, 12, 6, 10, 30)
      expect(Time).to receive(:now).and_return(now).at_least(:once)
      member = Account.create(email: "member@example.com")
      member.add_project(project)
      suspended_member = Account.create(email: "suspended@example.com", suspended_at: Time.utc(2026, 1, 1))
      suspended_member.add_project(project)
      installation = GithubInstallation.create(installation_id: 123, name: "test-org", type: "Organization", project_id: project.id)
      runner = GithubRunner.create(installation_id: installation.id, repository_name: "test-org/test-repo", label: "ubicloud")
      Strand.create_with_id(runner, prog: "Github::GithubRunnerNexus", label: "wait")
      other_account = Account.create(email: "other@example.com")
      other_project = Project.create(name: "other")
      other_installation = GithubInstallation.create(installation_id: 456, name: "other-org", type: "Organization", project_id: other_project.id)
      other_runner = GithubRunner.create(installation_id: other_installation.id, repository_name: "other-org/other-repo", label: "ubicloud")
      Strand.create_with_id(other_runner, prog: "Github::GithubRunnerNexus", label: "wait")
      create_vm(project_id: other_project.id)

      expect { prog.suspend }.to exit({"msg" => "project members suspended"})
      expect(member.reload.suspended_at).to eq now
      expect(suspended_member.reload.suspended_at).to eq Time.utc(2026, 1, 1)
      expect(other_account.reload.suspended_at).to be_nil
      expect(runner.semaphores_dataset.select_order_map(:name)).to eq ["destroy", "skip_deregistration"]
      expect(other_runner.semaphores_dataset.all).to eq []
      expect(Page.all).to eq []
    end

    it "opens an info page when the project still has VMs" do
      create_vm(project_id: project.id)
      expect { prog.suspend }.to exit({"msg" => "project members suspended"})
      page = Page.first
      expect(page.summary).to eq "Project #{project.ubid} suspended for unpaid invoice 2611-test still has resources"
      expect(page.severity).to eq "info"
      expect(page.details).to eq({"related_resources" => [project.ubid, invoice.ubid]})
    end

    it "opens an info page when the project still has PostgreSQL databases" do
      ps = PrivateSubnet.create(name: "test-ps", project_id: project.id, location_id: Location::HETZNER_FSN1_ID, net4: "10.0.0.0/26", net6: "fdfa::/64")
      PostgresResource.create(name: "pg", project_id: project.id, location_id: Location::HETZNER_FSN1_ID, target_vm_size: "standard-2", target_storage_size_gib: 128, target_version: "16", superuser_password: "x", private_subnet_id: ps.id)
      expect { prog.suspend }.to exit({"msg" => "project members suspended"})
      expect(Page.select_map(:summary)).to eq ["Project #{project.ubid} suspended for unpaid invoice 2611-test still has resources"]
    end

    it "opens an info page when the project still has Kubernetes clusters" do
      ps = PrivateSubnet.create(name: "test-ps", project_id: project.id, location_id: Location::HETZNER_FSN1_ID, net4: "10.0.0.0/26", net6: "fdfa::/64")
      KubernetesCluster.create(name: "kc", project_id: project.id, location_id: Location::HETZNER_FSN1_ID, private_subnet_id: ps.id, cp_node_count: 1, version: Option.selectable_kubernetes_versions.first, target_node_size: "standard-2")
      expect { prog.suspend }.to exit({"msg" => "project members suspended"})
      expect(Page.select_map(:summary)).to eq ["Project #{project.ubid} suspended for unpaid invoice 2611-test still has resources"]
    end
  end
end
