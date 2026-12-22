require "test_helper"

# Deleting an agent, or a call it made, must not stop on a row that still names
# it: every foreign key to agents or invocations either says what the database
# does (on_delete) or has an association on the model that removes its rows.
class AgentDependentsTest < ActiveSupport::TestCase
  test "every foreign key to an agent or an invocation is removed with it" do
    connection = ActiveRecord::Base.connection
    owners = { "agents" => Agent, "invocations" => Invocation }
    missing = connection.tables.flat_map { |table| connection.foreign_keys(table) }
      .select { |key| owners.key?(key.to_table) && key.on_delete.nil? }
      .reject do |key|
        owners[key.to_table].reflect_on_all_associations.any? do |association|
          association.macro.in?(%i[ has_many has_one ]) && association.options[:dependent] && !association.through_reflection? &&
            association.klass.table_name == key.from_table && association.foreign_key.to_s == key.column
        end
      end

    assert_empty missing.map { "#{it.from_table}.#{it.column} -> #{it.to_table}" }
  end
end
