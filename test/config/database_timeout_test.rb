require "test_helper"

# A busy host's disk can stall a commit past 5 s, so every production SQLite
# database waits 15 s for the lock before failing. A request waiting for a
# connection waits at least as long, or it fails at 5 s behind one that holds
# the lock (ActiveRecord::ConnectionTimeoutError, 15 Dec 2026).
class DatabaseTimeoutTest < ActiveSupport::TestCase
  test "every production SQLite database waits 15 seconds for a lock" do
    sqlite.each { assert_equal 15000, it.configuration_hash[:timeout], it.name }
  end

  test "every production SQLite database waits for a connection at least as long as for its lock" do
    sqlite.each { assert_operator it.configuration_hash[:checkout_timeout].to_f, :>=, it.configuration_hash[:timeout] / 1000.0, it.name }
  end

  # Falcon serves each request on a fiber, and each fiber leases a connection.
  test "with no RAILS_MAX_THREADS each database has 16 connections, enough for the web's fibers" do
    with_max_threads(nil) { |configs| configs.each { assert_operator it.configuration_hash[:max_connections].to_i, :>=, 16, it.name } }
  end

  # bin/jobs sizes its one process's pool this way (config/job_role.rb).
  test "RAILS_MAX_THREADS still sizes every database" do
    with_max_threads("40") { |configs| configs.each { assert_equal 40, it.configuration_hash[:max_connections].to_i, it.name } }
  end

  private
    def with_max_threads(value)
      previous = ENV["RAILS_MAX_THREADS"]
      value ? ENV["RAILS_MAX_THREADS"] = value : ENV.delete("RAILS_MAX_THREADS")
      configs = ActiveRecord::DatabaseConfigurations.new(Rails.application.config.database_configuration)
        .configs_for(env_name: "production").select { it.adapter == "sqlite3" }
      assert_equal 4, configs.size
      yield configs
    ensure
      ENV["RAILS_MAX_THREADS"] = previous
    end

    def sqlite
      ActiveRecord::Base.configurations.configs_for(env_name: "production").select { it.adapter == "sqlite3" }.tap { assert_equal 4, it.size }
    end
end
