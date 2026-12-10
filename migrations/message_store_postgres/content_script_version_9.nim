const ContentScriptVersion_9* = """
ALTER TABLE messages ADD proof VARCHAR default null;

-- Update to new version
UPDATE version SET version = 9 WHERE version = 8;

"""
