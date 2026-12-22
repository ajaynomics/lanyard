require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

class Workspace::OutboundContactTest < ActiveSupport::TestCase
  include AgentTestHelper

  test "reserve normalizes recipients, deduplicates within a workspace, and scopes keys per workspace" do
    alice = create_user(name: "Alice", email: "alice@example.test")
    first = Workspace.make(name: "First", owner: alice)
    second = Workspace.make(name: "Second", owner: alice)
    first.update!(self_serve: true)
    second.update!(self_serve: true)

    with_setting(:app, :self_serve_daily_new_recipients, 1) do
      Workspace::OutboundContact.reserve(first, [ "  Bob@Example.TEST ", "bob@example.test" ])
      assert_equal 1, first.outbound_contacts.count

      Workspace::OutboundContact.reserve(second, [ "bob@example.test" ])
      assert_equal 1, second.outbound_contacts.count
      assert_not_equal first.outbound_contacts.sole.recipient_key, second.outbound_contacts.sole.recipient_key

      assert_raises(Tool::Refusal) { Workspace::OutboundContact.reserve(first, [ "cara@example.test" ]) }
    end
  end
end
