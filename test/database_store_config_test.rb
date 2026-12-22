require "test_helper"

class DatabaseStoreConfigTest < ActiveSupport::TestCase
  test "an empty PostgreSQL primary uses migrations while the auxiliary stores load their own schemas" do
    stores = %w[ primary cache queue cable ].to_h { |name| [ :"#{name}_url", "postgresql://unused.invalid/app_#{name}" ] }
    databases = production_databases(stores.merge(adapter: "postgresql"))

    assert_equal %w[ primary cache queue cable ], databases.keys
    assert_equal [ "postgresql" ], databases.values.map(&:adapter).uniq
    assert_nil databases.fetch("primary").schema_dump, "db:prepare must not load the SQLite primary schema into PostgreSQL"
    %w[ cache queue cable ].each do |name|
      database = databases.fetch(name)
      assert_equal "#{name}_schema.rb", database.schema_dump
      assert_equal "db/#{name}_migrate", database.migrations_paths
    end
  end

  test "with no RAILS_MAX_THREADS each PostgreSQL store has 16 connections, enough for the web's fibers" do
    stores = %w[ primary cache queue cable ].to_h { |name| [ :"#{name}_url", "postgresql://unused.invalid/app_#{name}" ] }
    previous = ENV.delete("RAILS_MAX_THREADS")
    production_databases(stores.merge(adapter: "postgresql")).each_value { assert_equal 16, it.configuration_hash[:max_connections].to_i, it.name }
  ensure
    ENV["RAILS_MAX_THREADS"] = previous if previous
  end

  test "without opting in the four SQLite stores keep their schema files and paths" do
    databases = production_databases({})

    assert_equal %w[ primary cache queue cable ], databases.keys
    assert_equal [ "sqlite3" ], databases.values.map(&:adapter).uniq
    assert_equal %w[ schema.rb cache_schema.rb queue_schema.rb cable_schema.rb ], databases.values.map(&:schema_dump)
    assert_equal %w[ storage/production.sqlite3 storage/production_cache.sqlite3 storage/production_queue.sqlite3 storage/production_cable.sqlite3 ],
      databases.values.map(&:database)
  end

  private
    # Ask Rails which files db:prepare would load, without opening a connection.
    def production_databases(stores)
      config = Rails.application.config
      original_stores, original_env = config.x.database_store, Rails.env
      urls = %w[ DATABASE_URL PRIMARY_DATABASE_URL CACHE_DATABASE_URL QUEUE_DATABASE_URL CABLE_DATABASE_URL ]
      original_urls = urls.to_h { |key| [ key, ENV.delete(key) ] }
      config.x.database_store, Rails.env = stores, "production"
      ActiveRecord::DatabaseConfigurations.new(config.database_configuration).configs_for(env_name: "production").index_by(&:name)
    ensure
      config.x.database_store, Rails.env = original_stores, original_env
      ENV.update(original_urls)
    end
end
