# frozen_string_literal: true

Sequel.migration do
  change do
    create_table(:blocked_email_domain) do
      column :domain, :citext, primary_key: true
    end
  end
end
