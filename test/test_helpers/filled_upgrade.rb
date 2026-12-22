# Runs every migration after ARGV's version on DATABASE_URL, an empty database, and says what each one lost. Before each it
# puts a made-up row in every table without one and sets every link that is blank, so what an earlier migration added is
# there for a later one to lose. A process of its own (test/migrations/upgrade_keeps_linked_rows_test.rb): migrations
# read and write through the app's models.
class FilledUpgrade
  MADE = Time.utc(2026, 12, 1)

  def initialize(from) = @from = from

  def losses
    context.up(@from)
    context.migrations.map(&:version).select { it > @from }.flat_map do |version|
      fill
      before = linked_rows
      context.up(version)
      connection.schema_cache.clear!
      lost(before, linked_rows).map { "#{version}: #{it}" }
    end
  end

  private
    def connection = ActiveRecord::Base.lease_connection
    def context = ActiveRecord::Base.connection_pool.migration_context
    def tables = connection.tables - %w[ schema_migrations ar_internal_metadata ]
    def links(table) = connection.foreign_keys(table).to_h { [ it.column, it.to_table ] }

    # Each row by its id, with where its links point: { "agents" => { { "id" => 1 } => { "assignee_id" => 1 } } }.
    def linked_rows
      tables.to_h do |table|
        rows = connection.select_all("SELECT * FROM #{connection.quote_table_name(table)}").to_a
        [ table, rows.to_h { [ it.slice(*connection.primary_key(table)), it.slice(*links(table).keys) ] } ]
      end
    end

    # A table or column a migration takes away on purpose is no loss.
    def lost(before, after)
      before.slice(*after.keys).flat_map do |table, rows|
        kept = after[table]
        gone = (rows.keys - kept.keys).size
        moved = rows.slice(*kept.keys).flat_map { |id, row| row.filter_map { |column, to| column if kept[id].fetch(column, to) != to } }.uniq
        [ *("deleted #{gone} of #{rows.size} rows of #{table}" if gone.positive?), *moved.map { "changed the link #{table}.#{it}" } ]
      end
    end

    def fill
      rows = linked_rows
      left = rows.keys.select { rows[it].empty? }
      until left.empty?
        ready = left.select { |table| (links(table).values - [ table ] & left).empty? }
        raise "no row could be made for #{left.join(", ")}" if ready.empty?
        ready.each { insert it }
        left -= ready
      end
      set_blank_links
      blank = linked_rows.flat_map { |table, made| made.values.flat_map { |row| row.select { |_, to| to.nil? }.keys.map { "#{table}.#{it}" } } }
      raise "left blank: #{blank.uniq.join(", ")}" if blank.any?
    end

    def set_blank_links
      tables.each do |table|
        links(table).each do |column, to|
          name, key = connection.quote_table_name(table), connection.quote_column_name(column)
          connection.execute("UPDATE #{name} SET #{key} = (SELECT MIN(id) FROM #{connection.quote_table_name(to)}) WHERE #{key} IS NULL")
        end
      end
    end

    def insert(table)
      rules = connection.check_constraints(table).map(&:expression)
      row = connection.columns(table).filter_map do |column|
        next [ column.name, 1 ] if links(table).key?(column.name) || (column.name == "id" && column.type == :integer)
        next if column.name != "id" && (column.null || !column.default.nil? || column.default_function)
        [ column.name, allowed(column, rules) || made_up(column) ]
      end.to_h
      connection.execute("INSERT INTO #{connection.quote_table_name(table)} (#{row.keys.map { connection.quote_column_name(it) }.join(", ")}) VALUES (#{row.values.map { connection.quote(it) }.join(", ")})")
    end

    # The first value a check constraint lists for the column: role IN ('owner', ...), or PostgreSQL's = ANY (ARRAY['owner'...
    def allowed(column, rules)
      rules.each { |rule| rule[/\b#{column.name}\b[^\w]*(?:::\w+[^\w]*)*(?:IN\s*\(|= ANY \(+ARRAY\[)\s*'?([\w-]+)/i, 1]&.then { return it } }
      nil
    end

    def made_up(column)
      case column.type
      when :datetime, :date, :time then MADE
      when :integer, :bigint, :float, :decimal then 1
      when :boolean then true
      when :json, :jsonb then "{}"
      else "made-up"
      end
    end
end

ActiveRecord::Migration.verbose = false
losses = FilledUpgrade.new(Integer(ARGV.fetch(0))).losses
puts losses.presence || "nothing lost"
