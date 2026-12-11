-- A pending bounded question on a task, waiting for a decision that hands it back.
ALTER TABLE tasks ADD COLUMN question jsonb;
