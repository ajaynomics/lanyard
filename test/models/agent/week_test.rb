require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

# What each of the person's assistants did this week, read for the whole
# directory at once: the queries don't grow with the cards.
class Agent::WeekTest < ActiveSupport::TestCase
  include AgentTestHelper

  setup { @bob = create_user(name: "Bob") }

  test "reads every assistant's week in the same queries however many there are" do
    one = queries_for_week
    3.times { |n| replied(@bob.start_agent("Helper #{n}").conversation) }

    assert_equal one, queries_for_week
    assert_equal 4, Agent::Week.new(@bob).then { |week| @bob.agents.reload.count { week.items_for(it).any? } }
  end

  test "an assistant of someone else's workspace isn't read" do
    carol = create_user(name: "Carol")
    replied(carol.agents.sole.conversation)

    assert_empty Agent::Week.new(@bob).items_for(carol.agents.sole)
  end

  private
    def queries_for_week
      replied(@bob.agents.first.conversation)
      person = User.find(@bob.id)
      agents = person.agents.to_a
      count = 0
      counter = ->(*, payload) { count += 1 unless payload[:name] == "SCHEMA" }
      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
        week = Agent::Week.new(person)
        agents.each { week.items_for(it) }
      end
      count
    end

    def replied(conversation)
      entry = conversation.messages.maximum(:entry_id).to_i + 1
      conversation.messages.create!(entry_key: "e#{entry}", entry_id: entry, role: "assistant", content: "Done.")
    end
end
