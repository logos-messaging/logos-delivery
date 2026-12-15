const ContentScriptVersion_9* = """
ALTER TABLE messages ADD COLUMN IF NOT EXISTS proof VARCHAR default null;

-- The statement above reaches only the partitions attached to messages. A partition
-- table that is not attached, e.g. one left half built, needs the column too:
-- ATTACH PARTITION refuses a table that lacks a column of messages.
DO $$
DECLARE
    detached_partition REGCLASS;
BEGIN
    FOR detached_partition IN
        SELECT c.oid::regclass
          FROM pg_class c
          LEFT JOIN pg_inherits i ON i.inhrelid = c.oid
         WHERE c.relname ~ '^messages_[0-9]+_[0-9]+$'
           AND c.relkind = 'r'        -- only regular tables
           AND i.inhrelid IS NULL     -- not attached
           AND c.relnamespace =       -- only in the schema of messages
               (SELECT relnamespace FROM pg_class WHERE oid = 'messages'::regclass)
    LOOP
        EXECUTE format(
            'ALTER TABLE %s ADD COLUMN IF NOT EXISTS proof VARCHAR default null',
            detached_partition
        );
    END LOOP;
END $$;

-- Update to new version
UPDATE version SET version = 9 WHERE version = 8;

"""
