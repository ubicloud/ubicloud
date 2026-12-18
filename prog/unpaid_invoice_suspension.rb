# frozen_string_literal: true

class Prog::UnpaidInvoiceSuspension < Prog::Base
  subject_is :invoice

  def self.assemble(invoice)
    DB.transaction do
      strand = Strand.create_with_id(invoice, prog: "UnpaidInvoiceSuspension", label: "wait_final_reminder")
      invoice.record_final_reminder_deadline(invoice.send_final_reminder(48))
      strand
    end
  end

  def transaction_around_run?
    false
  end

  def before_run
    pop "invoice is no longer unpaid" unless invoice.status == "unpaid"
  end

  label def wait_final_reminder
    nap_until_deadline
    deadline = invoice.send_final_reminder(24)
    start_transaction do
      invoice.record_final_reminder_deadline(deadline)
      hop_wait_last_reminder
    end
  end

  label def wait_last_reminder
    nap_until_deadline
    hop_suspend
  end

  label def suspend
    project = invoice.project
    start_transaction do
      project.accounts_dataset.where(suspended_at: nil).all(&:suspend)
      GithubRunner.force_stop(GithubRunner.where(installation_id: project.github_installations_dataset.select(:id)).select(:id))
      if !project.vms_dataset.empty? || !project.postgres_resources_dataset.empty? || !project.kubernetes_clusters_dataset.empty?
        Prog::PageNexus.assemble("Project #{project.ubid} suspended for unpaid invoice #{invoice.invoice_number} still has resources",
          ["UnpaidInvoiceSuspension", project.ubid], [project.ubid, invoice.ubid], resource_id: project.id, severity: "info")
      end
      pop "project members suspended"
    end
  end

  def nap_until_deadline
    remaining = Time.new(invoice.content["final_reminder_deadline"]) - Time.now
    nap remaining if remaining > 0
  end
end
