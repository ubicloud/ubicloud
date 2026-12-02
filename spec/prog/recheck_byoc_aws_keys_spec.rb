# frozen_string_literal: true

require_relative "../model/spec_helper"

RSpec.describe Prog::RecheckByocAwsKeys do
  subject(:prog) { described_class.new(st) }

  let(:current_actions_digest) { Digest::SHA256.hexdigest(LocationCredentialAws::BYOC_REQUIRED_ACTIONS.join(",")) }

  let(:st) { Strand.create(prog: "RecheckByocAwsKeys", label: "check", stack: [{"last_location_id" => "00000000-0000-0000-0000-000000000000", "last_run_start" => Time.now.to_i, "actions_digest" => current_actions_digest, "renotify" => false}]) }

  let(:project) { Project.create(name: "byoc-project") }

  let(:location) { Location.create(name: "us-west-2", provider: "aws", project_id: project.id, display_name: "byoc-usw2", ui_name: "byoc-usw2", visible: true, byoc: true) }

  let(:credential) { LocationCredentialAws.create_with_id(location, access_key: "AKIATESTTESTTESTTEST", secret_key: "test-secret-key") }

  let(:problem) { "The IAM user is missing these permissions: ec2:CreateVpc" }

  before { credential }

  def expect_byoc_keys_missing(*missing)
    sts = expect_aws_byoc_client(Aws::STS::Client, "us-east-1")
    sts.stub_responses(:get_caller_identity, arn: "arn:aws:iam::123456789012:user/ubicloud")
    iam = expect_aws_byoc_client(Aws::IAM::Client, "us-east-1")
    iam.stub_responses(:simulate_principal_policy, evaluation_results: (LocationCredentialAws::BYOC_REQUIRED_ACTIONS - missing).map { {eval_action_name: it, eval_decision: "allowed"} })
  end

  def create_byoc_locations
    location.destroy
    ids = Array.new(2) { Location.generate_uuid }.sort
    ids.each_with_index.map do |id, index|
      loc = Location.create_with_id(id, name: "byoc-#{index}", provider: "aws", project_id: project.id, display_name: "byoc-#{index}", ui_name: "byoc-#{index}", visible: true, byoc: true)
      LocationCredentialAws.create_with_id(loc, access_key: "AKIATESTTESTTESTTEST", secret_key: "test-secret-key")
      loc
    end
  end

  describe "#start" do
    it "records the run start, resets the location position, and hops to check" do
      expect { prog.start }.to hop("check")
      expect(prog.last_run_start).to be_within(5).of(Time.now.to_i)
      expect(prog.last_location_id).to eq "00000000-0000-0000-0000-000000000000"
    end

    it "sets renotify and stores the digest when the stored digest is missing or different" do
      [nil, "different-digest"].each do |stored_digest|
        refresh_frame(prog, new_values: {"actions_digest" => stored_digest, "renotify" => false})

        expect { prog.start }.to hop("check")
        expect(prog.renotify).to be true
        expect(prog.actions_digest).to eq current_actions_digest
      end
    end

    it "does not set renotify when the stored digest matches the current one" do
      expect { prog.start }.to hop("check")
      expect(prog.renotify).to be false
      expect(prog.actions_digest).to eq current_actions_digest
    end
  end

  describe "#check" do
    it "hops to wait without calling AWS when no ready BYOC location is left" do
      location.update(state: "failed", state_message: "bad")
      Location.create(name: "byoc-checking", provider: "aws", project_id: project.id, display_name: "byoc-checking", ui_name: "byoc-checking", visible: true, byoc: true, state: "checking")
      Location.create(name: "private-ready", provider: "aws", project_id: project.id, display_name: "private-ready", ui_name: "private-ready", visible: true)
      deleted_project = Project.create(name: "deleted-project")
      deleted_project.update(visible: false)
      deleted_location = Location.create(name: "byoc-deleted", provider: "aws", project_id: deleted_project.id, display_name: "byoc-deleted", ui_name: "byoc-deleted", visible: true, byoc: true)
      LocationCredentialAws.create_with_id(deleted_location, access_key: "AKIATESTTESTTESTTEST", secret_key: "test-secret-key")
      expect(Aws::STS::Client).not_to receive(:new)

      expect { prog.check }.to hop("wait")
    end

    it "keeps a passing location clean" do
      expect_valid_aws_byoc_keys(location.name)

      expect { prog.check }.to nap(60)
      expect(prog.last_location_id).to eq location.id
      expect(location.reload.state_message).to be_nil
    end

    it "stores a new problem and hops to notify" do
      expect_byoc_keys_missing("ec2:CreateVpc")

      expect { prog.check }.to hop("notify")
      location.reload
      expect(location.state).to eq "ready"
      expect(location.state_message).to eq problem
      expect(prog.last_location_id).to eq location.id
    end

    it "does not notify again for the same problem" do
      location.update(state_message: problem)
      expect_byoc_keys_missing("ec2:CreateVpc")

      expect { prog.check }.to nap(60)
      expect(location.reload.state_message).to eq problem
    end

    it "notifies an unchanged problem when the required actions changed" do
      location.update(state_message: problem)
      refresh_frame(prog, new_values: {"renotify" => true})
      expect_byoc_keys_missing("ec2:CreateVpc")

      expect { prog.check }.to hop("notify")
      expect(location.reload.state_message).to eq problem
    end

    it "notifies when the problem changes" do
      location.update(state_message: problem)
      expect_byoc_keys_missing("ec2:CreateVpc", "s3:CreateBucket")

      expect { prog.check }.to hop("notify")
      expect(location.reload.state_message).to eq "The IAM user is missing these permissions: ec2:CreateVpc, s3:CreateBucket"
    end

    it "clears the warning when the keys pass again" do
      location.update(state_message: problem)
      expect_valid_aws_byoc_keys(location.name)

      expect { prog.check }.to nap(60)
      location.reload
      expect(location.state_message).to be_nil
      expect(location.state).to eq "ready"
    end

    it "keeps the stored warning when STS networking fails" do
      location.update(state_message: problem)
      sts = expect_aws_byoc_client(Aws::STS::Client, "us-east-1")
      sts.stub_responses(:get_caller_identity, Seahorse::Client::NetworkingError.new(SocketError.new("boom")))
      expect(Clog).to receive(:emit).with("could not re-check BYOC AWS keys", hash_including(location_id: location.id)).and_call_original

      expect { prog.check }.to nap(60)
      expect(location.reload.state_message).to eq problem
      expect(prog.last_location_id).to eq location.id
    end

    it "keeps the stored warning when IAM throttles" do
      location.update(state_message: problem)
      sts = expect_aws_byoc_client(Aws::STS::Client, "us-east-1")
      sts.stub_responses(:get_caller_identity, arn: "arn:aws:iam::123456789012:user/ubicloud")
      iam = expect_aws_byoc_client(Aws::IAM::Client, "us-east-1")
      iam.stub_responses(:simulate_principal_policy, "Throttling")
      expect(Clog).to receive(:emit).with("could not re-check BYOC AWS keys", hash_including(location_id: location.id)).and_call_original

      expect { prog.check }.to nap(60)
      expect(location.reload.state_message).to eq problem
      expect(prog.last_location_id).to eq location.id
    end

    it "does not notify when the location is deleted during the check" do
      sts = expect_aws_byoc_client(Aws::STS::Client, "us-east-1")
      sts.stub_responses(:get_caller_identity, ->(_context) {
        location.destroy
        {arn: "arn:aws:iam::123456789012:user/ubicloud"}
      })
      iam = expect_aws_byoc_client(Aws::IAM::Client, "us-east-1")
      iam.stub_responses(:simulate_principal_policy, evaluation_results: (LocationCredentialAws::BYOC_REQUIRED_ACTIONS - ["ec2:CreateVpc"]).map { {eval_action_name: it, eval_decision: "allowed"} })

      expect { prog.check }.to nap(60)
      expect(Location[location.id]).to be_nil
    end

    it "leaves a location that stopped being ready untouched" do
      failed_message = "AWS did not accept this access key and secret key. Check both values and that the access key is active."
      sts = expect_aws_byoc_client(Aws::STS::Client, "us-east-1")
      sts.stub_responses(:get_caller_identity, ->(_context) {
        location.update(state: "failed", state_message: failed_message)
        {arn: "arn:aws:iam::123456789012:user/ubicloud"}
      })
      iam = expect_aws_byoc_client(Aws::IAM::Client, "us-east-1")
      iam.stub_responses(:simulate_principal_policy, evaluation_results: (LocationCredentialAws::BYOC_REQUIRED_ACTIONS - ["ec2:CreateVpc"]).map { {eval_action_name: it, eval_decision: "allowed"} })

      expect { prog.check }.to nap(60)
      location.reload
      expect(location.state).to eq "failed"
      expect(location.state_message).to eq failed_message
    end

    it "visits the lowest ready BYOC location first" do
      locations = create_byoc_locations

      expect_valid_aws_byoc_keys(locations[0].name)
      expect { prog.check }.to nap(60)
      expect(prog.last_location_id).to eq locations[0].id
    end

    it "moves past the cursor to the next location, then hops to wait" do
      locations = create_byoc_locations
      refresh_frame(prog, new_values: {"last_location_id" => locations[0].id})

      expect_valid_aws_byoc_keys(locations[1].name)
      expect { prog.check }.to nap(60)
      expect(prog.last_location_id).to eq locations[1].id

      expect { prog.check }.to hop("wait")
    end
  end

  describe "#notify" do
    it "emails about the stored problem and continues the sweep" do
      location.update(state_message: problem)
      account = Account.create(email: "user@example.com")
      account.add_project(project)
      AccessControlEntry.create(project_id: project.id, subject_id: account.id, action_id: ActionType::NAME_MAP["Location:edit"])
      refresh_frame(prog, new_values: {"last_location_id" => location.id})

      expect { prog.notify }.to hop("check", nap: 60)
      expect(Mail::TestMailer.deliveries.length).to eq 1
      mail = Mail::TestMailer.deliveries.first
      expect(mail.to).to eq ["user@example.com"]
      expect(mail.text_part.body.to_s).to include(problem)
    end

    it "skips a location deleted since the check" do
      refresh_frame(prog, new_values: {"last_location_id" => Location.generate_uuid})

      expect { prog.notify }.to hop("check", nap: 60)
      expect(Mail::TestMailer.deliveries).to be_empty
    end
  end

  describe "#wait" do
    it "naps until the next run should start" do
      prog.last_run_start = Time.now.to_i - 60 * 60
      expected = 23 * 60 * 60 + 60
      expect { prog.wait }.to nap((expected - 5)..(expected + 5))
    end

    it "hops to start when it is time for the next run" do
      prog.last_run_start = Time.now.to_i - 24 * 60 * 60 - 1
      expect { prog.wait }.to hop("start")
    end
  end
end
