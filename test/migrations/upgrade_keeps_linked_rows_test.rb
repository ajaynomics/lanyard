require "test_helper"
require "open3"
require "tmpdir"

# Upgrading a filled install from the last public release deletes no row and changes no link. SQLite rebuilds a table to
# change most of its columns, and the rows linked to it stay (config/initializers/sqlite_migrations.rb). Each migration
# runs on a database with a row in every table and every link set (test/test_helpers/filled_upgrade.rb). Kept for every
# release: not one of the tests AGENTS.md has us delete once a migration has shipped.
class UpgradeKeepsLinkedRowsTest < ActiveSupport::TestCase
  # The last migration of the last published release, Lanyard 0.6.0. Each release moves it on: this line alone.
  RELEASED = 20261220230000
  # A pet's id and its owner's.
  PETS = [ [ 1, 1 ], [ 2, 2 ] ].freeze
  self.use_transactional_tests = false

  class Scratch < ActiveRecord::Base
    self.abstract_class = true
  end

  setup { @directory = Dir.mktmpdir("upgrade") }
  teardown do
    Scratch.remove_connection
    FileUtils.remove_entry(@directory)
  end

  test "on SQLite, a filled database keeps every row and every link" do
    assert_upgrade_keeps "sqlite3:#{File.join(@directory, "scratch.sqlite3")}"
  end

  if ActiveRecord::Base.connection_db_config.adapter == "postgresql"
    test "on PostgreSQL, a filled database keeps every row and every link" do
      here = ActiveRecord::Base.lease_connection
      name = "upgrade_#{Process.pid}_#{SecureRandom.hex(4)}"
      here.create_database(name)
      uri = URI(ActiveRecord::Base.connection_db_config.configuration_hash[:url] || ENV.fetch("DATABASE_URL"))
      assert_upgrade_keeps uri.dup.tap { it.path = "/#{name}" }.to_s
    ensure
      Scratch.remove_connection
      here&.drop_database(name) if name
    end
  end

  # What covers a migration nobody has written yet: no line of its own is needed.
  test "on SQLite, a migration that rebuilds a table keeps the rows that cascade from it" do
    pets_and_owners

    migrate { remove_column :owners, :gone, :string }

    assert_not Scratch.lease_connection.column_exists?(:owners, :gone), "the migration ran"
    assert_equal PETS, pets
  end

  test "on SQLite, a migration stopped partway changes nothing, and run again it finishes" do
    connection = pets_and_owners
    before = connection.select_rows("SELECT name, sql FROM sqlite_master ORDER BY name")
    stopped = true
    steps = lambda do |migration|
      migration.add_column :owners, :email, :string
      migration.remove_column :owners, :gone, :string
      raise "stopped" if stopped
      migration.add_index :owners, :email
    end

    error = assert_raises(StandardError) { migrate { steps.call(self) } }

    assert_match(/stopped/, error.message)
    assert_equal before, connection.select_rows("SELECT name, sql FROM sqlite_master ORDER BY name")
    assert_equal PETS, pets
    assert_empty Scratch.connection_pool.schema_migration.versions
    assert_equal 1, connection.select_value("PRAGMA foreign_keys")

    stopped = false
    migrate { steps.call(self) }

    assert_equal %w[ email id name ], connection.columns(:owners).map(&:name).sort
    assert connection.index_exists?(:owners, :email)
    assert_equal PETS, pets
    assert_equal [ "1" ], Scratch.connection_pool.schema_migration.versions
    assert_equal 1, connection.select_value("PRAGMA foreign_keys")
  end

  test "on SQLite, a migration that leaves a link to a row it deleted is undone, naming the table" do
    connection = pets_and_owners

    error = assert_raises(StandardError) { migrate { execute "DELETE FROM owners WHERE id = 1" } }

    assert_match(/links to rows that are gone, in: pets\b/, error.message)
    assert_equal 2, connection.select_value("SELECT COUNT(*) FROM owners")
    assert_empty Scratch.connection_pool.schema_migration.versions
    assert_equal 1, connection.select_value("PRAGMA foreign_keys")
  end

  test "on SQLite, a link that was broken before the migration doesn't stop it" do
    connection = pets_and_owners
    connection.disable_referential_integrity { connection.execute "DELETE FROM owners WHERE id = 1" }

    migrate { remove_column :owners, :gone, :string }

    assert_not connection.column_exists?(:owners, :gone), "the migration ran"
    assert_equal PETS, pets
  end

  # A Rails upgrade that changes either method fails here: read config/initializers/sqlite_migrations.rb against the new
  # ones, and the tests above, before changing this copy.
  test "Rails still runs a migration's transaction as config/initializers/sqlite_migrations.rb takes it to" do
    ours = ActiveRecord::Migrator.instance_method(:ddl_transaction)
    assert_equal Rails.root.join("config/initializers/sqlite_migrations.rb").to_s, ours.source_location.first

    assert_equal <<~RUBY, source_of(ours.super_method)
      def ddl_transaction(migration, &block)
        if use_transaction?(migration)
          connection.transaction(&block)
        else
          yield
        end
      end
    RUBY
    assert_equal <<~RUBY, source_of(ActiveRecord::Migrator.instance_method(:use_transaction?))
      def use_transaction?(migration)
        !migration.disable_ddl_transaction && connection.supports_ddl_transactions?
      end
    RUBY
  end

  private
    # A scratch SQLite database whose pets go when their owner does.
    def pets_and_owners
      Scratch.establish_connection(adapter: "sqlite3", database: File.join(@directory, "rebuild.sqlite3"))
      Scratch.connection_pool.schema_migration.create_table
      Scratch.connection_pool.internal_metadata.create_table
      Scratch.lease_connection.tap do |connection|
        connection.create_table(:owners) { it.string :name, :gone }
        connection.create_table(:pets) { it.references :owner, foreign_key: { on_delete: :cascade } }
        connection.execute "INSERT INTO owners (id, name) VALUES (1, 'Ada'), (2, 'Bea')"
        connection.execute "INSERT INTO pets (id, owner_id) VALUES (1, 1), (2, 2)"
      end
    end

    def pets = Scratch.lease_connection.select_rows("SELECT id, owner_id FROM pets ORDER BY id")

    # Runs a migration made of the block as bin/rails db:migrate would, on the scratch database.
    def migrate(&change)
      migration = Class.new(ActiveRecord::Migration::Current) do
        def self.name = "ChangeOwners"
        define_method(:up, &change)
      end.new("ChangeOwners", 1)
      connection, pool, tasks = Scratch.lease_connection, Scratch.connection_pool, ActiveRecord::Tasks::DatabaseTasks
      tasks.define_singleton_method(:migration_connection) { connection }
      ActiveRecord::Migration.suppress_messages { ActiveRecord::Migrator.new(:up, [ migration ], pool.schema_migration, pool.internal_metadata).migrate }
    ensure
      tasks&.singleton_class&.remove_method(:migration_connection)
    end

    def source_of(method)
      file, line = method.source_location
      lines = File.readlines(file).drop(line - 1)
      indent = lines.first[/\A */]
      lines.take(lines.index("#{indent}end\n") + 1).map { it.delete_prefix(indent) }.join
    end

    # Never this checkout's db/schema.rb: nothing here writes it.
    def assert_upgrade_keeps(url)
      env = { "RAILS_ENV" => "test", "DATABASE_URL" => url }
      output, status = Open3.capture2e(env, "bin/rails", "runner", "test/test_helpers/filled_upgrade.rb", RELEASED.to_s, chdir: Rails.root.to_s)
      assert status.success?, output.last(3_000)
      assert_equal "nothing lost", output.lines.last.to_s.strip, output.last(3_000)
    end
end
