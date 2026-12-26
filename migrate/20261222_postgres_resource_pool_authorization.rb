# frozen_string_literal: true

# Ids are fixed ubids whose base32 spells the name, as for the other action
# types. The Member tag gets PostgresPool:view only.
Sequel.migration do
  up do
    run <<~SQL
      INSERT INTO
        action_type (id, name)
      VALUES
        ('ffffffff-ff00-835a-87ff-f05ac0d85dc0', 'PostgresPool:view'),   -- ttzzzzzzzz021gzzz0pp0v1ew1
        ('ffffffff-ff00-835a-87c1-6b019872b4e0', 'PostgresPool:create'), -- ttzzzzzzzz021gz0pp0create1
        ('ffffffff-ff00-835a-87ff-f05ac07343a0', 'PostgresPool:edit'),   -- ttzzzzzzzz021gzzz0pp0ed1t0
        ('ffffffff-ff00-835a-87c1-6b01ae0bb4e0', 'PostgresPool:delete'); -- ttzzzzzzzz021gz0pp0de1ete0
    SQL

    run <<~SQL
      INSERT INTO
        action_tag (id, name)
      VALUES
        ('ffffffff-ff00-834a-87ff-ff82d6028210', 'PostgresPool:all'); -- tazzzzzzzz021gzzzz0pp0a111
    SQL

    run <<~SQL
      INSERT INTO
        applied_action_tag (tag_id, action_id)
      VALUES
        ('ffffffff-ff00-834a-87ff-ff82d6028210', 'ffffffff-ff00-835a-87ff-f05ac0d85dc0'), -- PostgresPool:all -> :view
        ('ffffffff-ff00-834a-87ff-ff82d6028210', 'ffffffff-ff00-835a-87c1-6b019872b4e0'), -- PostgresPool:all -> :create
        ('ffffffff-ff00-834a-87ff-ff82d6028210', 'ffffffff-ff00-835a-87ff-f05ac07343a0'), -- PostgresPool:all -> :edit
        ('ffffffff-ff00-834a-87ff-ff82d6028210', 'ffffffff-ff00-835a-87c1-6b01ae0bb4e0'); -- PostgresPool:all -> :delete
    SQL

    run <<~SQL
      INSERT INTO
        applied_action_tag (tag_id, action_id)
      VALUES
        ('ffffffff-ff00-834a-87ff-ff828ea2dd80', 'ffffffff-ff00-835a-87ff-f05ac0d85dc0'); -- Member (tazzzzzzzz021gzzzz0member0) -> PostgresPool:view
    SQL
  end

  down do
    run "DELETE FROM applied_action_tag WHERE tag_id = 'ffffffff-ff00-834a-87ff-ff82d6028210';"
    run "DELETE FROM applied_action_tag WHERE action_id = 'ffffffff-ff00-835a-87ff-f05ac0d85dc0';"
    run "DELETE FROM action_type WHERE name LIKE 'PostgresPool:%';"
    run "DELETE FROM action_tag WHERE name = 'PostgresPool:all' AND project_id IS NULL;"
  end
end
