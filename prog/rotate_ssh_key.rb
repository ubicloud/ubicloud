# frozen_string_literal: true

class Prog::RotateSshKey < Prog::Base
  subject_is :sshable
  semaphore :destroy

  def transaction_around_run?
    false
  end

  def before_run
    start_transaction { pop "sshable is gone" } unless sshable
    super
  end

  label def start
    register_deadline(nil, 10 * 60, message: "rotate the login key of #{sshable.ubid}")
    start_transaction do
      sshable.lock!
      sshable.update(raw_private_key_2: SshKey.generate.keypair) unless sshable.raw_private_key_2
      # A strand run cannot outlive its lease, so no running label still holds a key list without the new key.
      nap_hop(Strand::LEASE_EXPIRATION, :rotate)
    end
  end

  label def rotate
    proven = sshable.values.slice(:raw_private_key_1, :raw_private_key_2)
    old_key, new_key = sshable.keys
    start_transaction { pop "no login key rotation in progress" } unless new_key

    old_public_key = old_key.public_key
    new_public_key = new_key.public_key
    swap_key = "s|#{old_public_key}|#{new_public_key}|"

    sshable.cmd(<<SH, new_key: new_public_key)
set -ueo pipefail
grep -qxF :new_key ~/.ssh/authorized_keys || printf '\\n%s\\n' :new_key >> ~/.ssh/authorized_keys
SH

    sshable.start_fresh_session(keys: [new_key]) do |sess|
      sshable.cmd(<<SH, session: sess, old_key: old_public_key, new_key: new_public_key, swap_key:)
set -ueo pipefail
sudo true
tmp=$(mktemp ~/.ssh/authorized_keys.XXXXXX)
trap 'rm -f "$tmp"' EXIT
grep -avF :old_key ~/.ssh/authorized_keys > "$tmp"
grep -qxF :new_key "$tmp"
sync "$tmp"
mv "$tmp" ~/.ssh/authorized_keys
rm -f ~/.ssh/authorized_keys2
sync ~/.ssh
if sudo test -e /home/rhizome/.ssh/authorized_keys; then
  rhizome_tmp=/home/rhizome/.ssh/authorized_keys.$$
  sudo install -o rhizome -g rhizome -m 0600 /dev/null "$rhizome_tmp"
  echo :new_key | sudo tee "$rhizome_tmp" > /dev/null
  sudo sync "$rhizome_tmp"
  sudo mv "$rhizome_tmp" /home/rhizome/.ssh/authorized_keys
  sudo sync /home/rhizome/.ssh
fi
if sudo test -e /root/.ssh/authorized_keys; then
  sudo sed -i :swap_key /root/.ssh/authorized_keys
fi
SH
    end

    start_transaction do
      changed_records = sshable.this
        .where(proven)
        .update(raw_private_key_1: Sequel[:raw_private_key_2], raw_private_key_2: nil)

      fail "Unexpected number of changed records: #{changed_records}" unless changed_records == 1

      Vm.where(id: sshable.id).update(public_key: new_public_key)
      hop_test_rotation
    end
  end

  label def test_rotation
    sshable.start_fresh_session { sshable.cmd("true", session: it) }

    start_transaction { pop "key rotated successfully" }
  end
end
