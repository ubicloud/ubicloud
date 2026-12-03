# frozen_string_literal: true

Sequel.migration do
  id = "6b303227-e618-8820-99e4-fd994d015221"

  up do
    run <<~SQL
      INSERT INTO location (provider, display_name, name, ui_name, visible, dedicated, id) VALUES
        -- eu-west-u1-dedicated (UBID: 10dcr349z6325k7jfv6ad05923)
        ('ubicloud', 'eu-west-u1-dedicated', 'eu-west-u1-dedicated', 'Amsterdam, NL (Dedicated)', false, true, '#{id}');
    SQL

    from(:strand).insert(id:, prog: "LocationNexus", label: "wait")
  end

  down do
    from(:strand).where(id:).delete
    from(:location).where(id:).delete
  end
end
