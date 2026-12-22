# Keep linked rows when SQLite rebuilds a table. To change most columns Rails copies the table and drops the old one,
# with foreign keys off, or the drop takes every row whose key cascades from it. SQLite ignores that switch inside a
# transaction, and Rails runs each migration in one. So they go off before it opens and come back on after it closes. A
# migration that stops partway is still undone whole, and can be run again.
#
# Off for the whole migration, they don't cascade its own deletes either: it removes the linked rows itself. One that
# breaks a link is undone, naming the table. A link broken before it began doesn't stop it.
#
# Migrator#ddl_transaction is private; Rails offers nowhere public to stand between the two. Checked against Rails
# 8.2.0.alpha at 769a5e1a1b57: test/migrations/upgrade_keeps_linked_rows_test.rb fails if a later one changes it.
ActiveSupport.on_load(:active_record) do
  ActiveRecord::Migrator.prepend(Module.new do
    private
      def ddl_transaction(migration)
        return super unless connection.adapter_name == "SQLite" && use_transaction?(migration)

        connection.disable_referential_integrity do
          broken = broken_links
          super(migration) do
            yield
            tables = (broken_links - broken).map(&:first).uniq
            raise ActiveRecord::InvalidForeignKey, "The migration left links to rows that are gone, in: #{tables.join(", ")}" if tables.any?
          end
        end
      end

      # Each as its table, row and the table it points to.
      def broken_links = connection.select_rows("PRAGMA foreign_key_check").map { it.first(3) }
  end)
end
