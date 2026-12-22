# Each note row comes into its agent's memory log once, as a note line with
# its key, body and last change, unless the log already holds that key. The
# notes stay as they are. Keys compare as
# read, since either side may have stored one sealed (EncryptsContent).
class BackfillMemoryLinesFromNotes < ActiveRecord::Migration[8.2]
  def up
    key = Note.type_for_attribute(:key)
    held = select_rows("SELECT agent_id, key FROM memory_lines").to_set { |agent, stored| [ agent, key.deserialize(stored) ] }
    select_rows("SELECT agent_id, key, body, updated_at FROM notes ORDER BY id").each do |agent, stored, body, at|
      next unless held.add?([ agent, key.deserialize(stored) ])
      execute "INSERT INTO memory_lines (agent_id, kind, key, body, created_at, updated_at) " \
        "VALUES (#{[ agent, "note", stored, body, at, at ].map { quote(it) }.join(", ")})"
    end
  end

  def down = raise ActiveRecord::IrreversibleMigration
end
