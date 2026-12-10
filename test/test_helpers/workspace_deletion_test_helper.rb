module WorkspaceDeletionTestHelper
  def refuse_workspace_delete(workspace)
    Workspace.with_connection do |db|
      if db.adapter_name == "PostgreSQL"
        db.execute <<~SQL
          CREATE FUNCTION pg_temp.refuse_workspace_delete() RETURNS trigger LANGUAGE plpgsql AS $$
          BEGIN RAISE EXCEPTION 'synthetic refusal'; END; $$
        SQL
        db.execute <<~SQL
          CREATE TRIGGER refuse_workspace_delete BEFORE DELETE ON workspaces
          FOR EACH ROW WHEN (OLD.id = #{workspace.id}) EXECUTE FUNCTION pg_temp.refuse_workspace_delete()
        SQL
      else
        db.execute <<~SQL
          CREATE TEMP TRIGGER refuse_workspace_delete BEFORE DELETE ON workspaces
          WHEN OLD.id = #{workspace.id}
          BEGIN SELECT RAISE(ABORT, 'synthetic refusal'); END;
        SQL
      end

      yield
    ensure
      if db.adapter_name == "PostgreSQL"
        db.execute("DROP TRIGGER IF EXISTS refuse_workspace_delete ON workspaces")
        db.execute("DROP FUNCTION IF EXISTS pg_temp.refuse_workspace_delete()")
      else
        db.execute("DROP TRIGGER IF EXISTS temp.refuse_workspace_delete")
      end
    end
  end
end
