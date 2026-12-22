require "test_helper"

# A question is her card's heading and its Needs you line, in the agent's own
# words: it names people as she knows them, never by their number.
class Tool::AskPersonTest < ActiveSupport::TestCase
  test "the question asks for people by their name, not their number" do
    description = Tool::AskPerson.schema.dig("properties", "question", "description").to_s

    assert_match(/name/i, description)
    assert_match(/not.*number/i, description)
  end

  test "later? is true only when wait is boolean false, and refusal enforces wait: false boundaries" do
    agent_invocation = Invocation.new(call_id: "call_1", arguments: { "question" => "Ready?", "wait" => false, "expires_in_hours" => 6 })
    later_tool = Tool::AskPerson.new(agent_invocation)
    assert_predicate later_tool, :later?
    assert_equal 6.hours, later_tool.expires_in
    assert_nil later_tool.refusal

    [ {}, { "wait" => true }, { "wait" => "false" } ].each do |args|
      tool = Tool::AskPerson.new(Invocation.new(call_id: "call_2", arguments: args.merge("question" => "Ready?")))
      assert_not tool.later?, "#{args.inspect} should not be later?"
      assert_nil tool.expires_in
    end

    helper_later = Tool::AskPerson.new(Invocation.new(call_id: "helper_1/call_1", arguments: { "question" => "Ready?", "wait" => false }))
    assert_match(/helper waits/i, helper_later.refusal)

    waiting_with_expiry = Tool::AskPerson.new(Invocation.new(call_id: "call_3", arguments: { "question" => "Ready?", "expires_in_hours" => 6 }))
    assert_match(/wait: false/, waiting_with_expiry.refusal)
  end
end
