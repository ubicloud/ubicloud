# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe EmberTemplate do
  let(:template) { create_ember_template }

  it "generates ct-prefixed ubids" do
    expect(described_class.generate_ubid.to_s).to start_with("ct")
  end

  it "reports whether it can be restored from" do
    expect(template).to be_ready
    template.update(state: "building")
    expect(template).not_to be_ready
  end
end
