# frozen_string_literal: true

Sequel.migration do
  up do
    # This function converts a UUID to its UBID string, returning the same
    # value as `UBID.to_ubid(uuid)` (e.g. `SELECT uuid_to_ubid(id) FROM vm`).
    #
    # This can be used to show ubids in SQL queries, without needing to
    # convert ids in Ruby.
    run <<~SQL
      CREATE FUNCTION uuid_to_ubid(id uuid) RETURNS text AS $$
      DECLARE
        b bit(128);
        bits bit(130);
        ubid text = '';
      BEGIN
        -- bit positions count from 1 at the most significant bit
        b = ('x' || replace(id::text, '-', ''))::bit(128);

        -- 10 bit type
        bits = substring(b, 55, 10)
          -- 54 bit timestamp, version and random, with parity bit
          || substring(b, 1, 54) || (bit_count(substring(b, 1, 54)) % 2)::integer::bit(1)
          -- 64 bit variant and random, with parity bit
          || substring(b, 65, 64) || (bit_count(substring(b, 65, 64)) % 2)::integer::bit(1);

        -- 26 base32 characters, 5 bits each
        FOR i IN 0..25 LOOP
          ubid = ubid || substr('0123456789abcdefghjkmnpqrstvwxyz', substring(bits, i * 5 + 1, 5)::integer + 1, 1);
        END LOOP;

        RETURN ubid;
      END
      $$ LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE;
    SQL
  end

  down do
    run "DROP FUNCTION uuid_to_ubid(uuid)"
  end
end
