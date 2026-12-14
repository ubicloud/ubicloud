# frozen_string_literal: true

Sequel.migration do
  up do
    run <<~SQL
      CREATE FUNCTION ubid_to_uuid(ubid text) RETURNS uuid AS $$
      DECLARE
        s text = translate(lower(ubid), 'oil', '011');
        bits varbit = B'';
        n integer;
      BEGIN
        IF length(ubid) <> 26 THEN
          RETURN NULL;
        END IF;

        FOR i IN 1..26 LOOP
          n = position(substr(s, i, 1) IN '0123456789abcdefghjkmnpqrstvwxyz') - 1;
          IF n < 0 THEN
            RETURN NULL;
          END IF;
          bits = bits || n::bit(5);
        END LOOP;

        IF bit_count(substring(bits, 11, 55)) % 2 = 1 OR bit_count(substring(bits, 66, 65)) % 2 = 1 THEN
          RETURN NULL;
        END IF;

        bits = substring(bits, 11, 54) || substring(bits, 1, 10) || substring(bits, 66, 64);

        RETURN (lpad(to_hex(substring(bits, 1, 64)::bigint), 16, '0') || lpad(to_hex(substring(bits, 65, 64)::bigint), 16, '0'))::uuid;
      END
      $$ LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE;
    SQL
  end

  down do
    run "DROP FUNCTION ubid_to_uuid(text)"
  end
end
