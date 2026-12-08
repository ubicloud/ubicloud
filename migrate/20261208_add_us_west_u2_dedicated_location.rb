# frozen_string_literal: true

Sequel.migration do
  id = "ad6b5495-7d60-8020-b2b6-73d001005f64"

  up do
    run <<~SQL
      INSERT INTO location (provider, display_name, name, ui_name, visible, dedicated, id) VALUES
        -- us-west-u2-dedicated (UBID: 10nnnn95bxc20pav77m0101fp9)
        ('ubicloud', 'us-west-u2-dedicated', 'us-west-u2-dedicated', 'Los Angeles, US (Dedicated)', false, true, '#{id}');
    SQL

    from(:strand).insert(id:, prog: "LocationNexus", label: "wait")
  end

  down do
    from(:strand).where(id:).delete
    from(:location).where(id:).delete
  end
end
