require "test_helper"
require "open3"

# The PostgreSQL stores' boot check (config/initializers/postgresql_stores.rb)
# may not connect: db:prepare boots the app before it creates a missing
# database, so a check that connected stopped a fresh install at boot (PG
# rehearsal 5, 16 Dec). Two stores on one database are told apart from their
# URLs instead.
class PostgresqlStoresTest < ActiveSupport::TestCase
  test "two stores on the same host, port and database fail the boot, naming both" do
    configs = stores(primary: { port: nil }, cache: { port: 5432, database: "app_primary" })

    error = assert_raises(ArgumentError) { PostgresqlStores.check_distinct!(configs) }
    assert_equal "PostgreSQL primary and cache stores must use distinct databases", error.message
  end

  test "stores whose database names match on another host or port are distinct" do
    assert_nothing_raised do
      PostgresqlStores.check_distinct!(stores(cache: { database: "app_primary", host: "other.example.test" }))
      PostgresqlStores.check_distinct!(stores(cache: { database: "app_primary", port: 5433 }))
    end
  end

  # The PostgreSQL runs of bin/ci and core-ci only: it needs a server that can create databases.
  if ENV["DATABASE_URL"].to_s.start_with?("postgres")
    test "db:prepare creates a store's missing database, and production boots without connecting but not on one database twice" do
      server = ActiveRecord::Base.connection_db_config.configuration_hash
      names = %w[ primary cache queue cable ].to_h { [ it, "boot_#{SecureRandom.hex(4)}_#{it}" ] }
      admin = PG.connect(host: server[:host], port: server[:port], user: server[:username], password: server[:password], dbname: "postgres")
      names.except("cache").each_value { admin.exec("CREATE DATABASE #{admin.quote_ident(it)}") }

      env = { "RAILS_ENV" => "production", "SECRET_KEY_BASE_DUMMY" => "1", "DATABASE_URL" => nil, "SCHEMA" => nil,
              "DATABASE_STORE__ADAPTER" => "postgresql" }
      names.each { |store, name| env["DATABASE_STORE__#{store.upcase}_URL"] = url(server, name) }
      output, status = Open3.capture2e(env, "timeout", "-k", "10", "300", "bin/rails", "db:prepare", chdir: Rails.root.to_s)

      assert status.success?, "db:prepare exited #{status.exitstatus}:\n#{output.lines.last(20).join}"
      assert_equal 1, admin.exec_params("SELECT 1 FROM pg_database WHERE datname = $1", [ names["cache"] ]).ntuples

      env["DATABASE_STORE__CABLE_URL"] = env["DATABASE_STORE__QUEUE_URL"]
      output, status = Open3.capture2e(env, "timeout", "-k", "10", "300", "bin/rails", "runner", "", chdir: Rails.root.to_s)
      assert_not status.success?, "production booted with the queue and cable stores on one database"
      assert_match "PostgreSQL queue and cable stores must use distinct databases", output
    ensure
      names&.each_value { admin&.exec("DROP DATABASE IF EXISTS #{admin.quote_ident(it)} WITH (FORCE)") }
      admin&.close
    end
  end

  private
    def stores(**changes)
      %i[ primary cache queue cable ].to_h do |store|
        hash = { adapter: "postgresql", host: "db.example.test", port: 5432, database: "app_#{store}" }.merge(changes.fetch(store, {}))
        [ store, ActiveRecord::DatabaseConfigurations::HashConfig.new("production", store.to_s, hash) ]
      end
    end

    def url(server, database)
      credentials = [ server[:username], server[:password] ].compact.map { ERB::Util.url_encode(it) }.join(":")
      "postgresql://#{credentials}@#{server[:host]}:#{server[:port]}/#{database}"
    end
end
