# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe EmberTemplateHost do
  it "belongs to a template and a host" do
    template = create_ember_template
    host = create_ember_host
    row = described_class.create(ember_template_id: template.id, vm_host_id: host.id)
    expect(row.ember_template.id).to eq(template.id)
    expect(row.vm_host.id).to eq(host.id)
  end
end
