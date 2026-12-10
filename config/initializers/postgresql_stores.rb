Rails.application.config.after_initialize do
  next unless Rails.env.production? && DurableAssistants.config(:database_store, :adapter).present?

  raise ArgumentError, "SCHEMA must be unset for PostgreSQL stores" if ENV.key?("SCHEMA")

  databases = []

  {
    primary: ActiveRecord::Base,
    cache: SolidCache::Record,
    queue: SolidQueue::Record,
    cable: SolidCable::Record
  }.each do |store, model|
    pool = model.connection_pool
    unless pool.db_config.name == store.to_s && pool.db_config.adapter == "postgresql"
      raise ArgumentError, "#{store} must use its own PostgreSQL store"
    end

    # An option in the URL can override the setting in database.yml.
    expected_schema_source = store == :primary ? false : nil
    unless pool.db_config.configuration_hash[:schema_dump] == expected_schema_source
      raise ArgumentError, "PostgreSQL #{store} store must use its configured schema source"
    end

    database = pool.with_connection { |connection| connection.select_value("SELECT current_database()") }
    if database.blank? || databases.include?(database)
      raise ArgumentError, "PostgreSQL #{store} store must use a distinct database"
    end
    databases << database
  rescue ActiveRecord::ConnectionNotEstablished, ActiveRecord::StatementInvalid
    raise "PostgreSQL #{store} store is unavailable", cause: nil
  end
end
