# frozen_string_literal: true

module Ubicloud
  class UsageAlert < BaseModel
    extend BaseList
    include BaseDestroy

    set_prefix "va"

    set_fragment "usage-alert"

    set_direct_columns :name, :limit, :email

    # Create a usage alert for the project.
    def self.create(adapter, name:, limit:)
      new(adapter, adapter.post(fragment, name:, limit:))
    end

    # Return the spending cutoff for the project.
    def self.cutoff(adapter)
      adapter.get("#{fragment}/cutoff")
    end

    # Set the spending cutoff for the project.
    def self.set_cutoff(adapter, limit)
      adapter.post("#{fragment}/cutoff", limit:)
    end

    # Remove the spending cutoff for the project.
    def self.remove_cutoff(adapter)
      adapter.delete("#{fragment}/cutoff")
    end

    def initialize(adapter, values)
      @adapter = adapter
      @values = values
    end

    private

    # The path to use for usage alerts.
    def _path
      "#{self.class.fragment}/#{id}"
    end
  end
end
