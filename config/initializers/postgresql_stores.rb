# The checks never connect: db:prepare boots the app before it creates a
# missing database, so a boot that connected could never create one. A store
# that is down fails where it is first used (bin/docker-entrypoint's db:prepare
# for the web, Solid Queue's registration for jobs).
module PostgresqlStores
  # Two stores on one database would share its tables; tell them apart by the
  # host, port and database in their URLs.
  def self.check_distinct!(db_configs)
    db_configs.each_with_object({}) do |(store, db_config), seen|
      hash = db_config.configuration_hash
      place = [ hash[:host].to_s, (hash[:port] || 5432).to_i, hash[:database].to_s ]
      raise ArgumentError, "PostgreSQL #{seen[place]} and #{store} stores must use distinct databases" if seen.key?(place)

      seen[place] = store
    end
  end
end

Rails.application.config.after_initialize do
  next unless Rails.env.production? && DurableAssistants.config(:database_store, :adapter).present?

  raise ArgumentError, "SCHEMA must be unset for PostgreSQL stores" if ENV.key?("SCHEMA")

  db_configs = {
    primary: ActiveRecord::Base,
    cache: SolidCache::Record,
    queue: SolidQueue::Record,
    cable: SolidCable::Record
  }.to_h do |store, model|
    db_config = model.connection_pool.db_config
    unless db_config.name == store.to_s && db_config.adapter == "postgresql"
      raise ArgumentError, "#{store} must use its own PostgreSQL store"
    end

    # An option in the URL can override the setting in database.yml.
    expected_schema_source = store == :primary ? false : nil
    unless db_config.configuration_hash[:schema_dump] == expected_schema_source
      raise ArgumentError, "PostgreSQL #{store} store must use its configured schema source"
    end

    [ store, db_config ]
  end
  PostgresqlStores.check_distinct!(db_configs)
end
