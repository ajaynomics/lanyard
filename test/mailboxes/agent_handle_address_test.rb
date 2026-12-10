require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"

# An agent's address names it and the person who made it: marco.maya@ is
# Marco, Maya's agent. An address it had before still reaches it.
class AgentHandleAddressTest < ActionMailbox::TestCase
  include AgentTestHelper, EmailTestHelper

  setup do
    install_sidecar_settings
    install_email_settings
    @maya = create_user(name: "Maya").tap { it.update!(username: "maya") }
    @marco = @maya.agents.sole
    Agent.where(id: @marco.id).update_all(name: "Marco", email_name: "marco")
    @marco.reload
    @robin = create_user(name: "Robin").tap { it.update!(username: "robin") }
    @submissions = []
    stub_request(:post, "#{SIDECAR}/v1/conversations").to_return(status: 201, body: { id: "c-thread" }.to_json)
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/c-thread/submissions\z}).to_return { |request|
      @submissions << JSON.parse(request.body)
      { status: 202, body: { id: 1, status: "queued" }.to_json } }
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/c-thread/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
  end

  teardown do
    remove_email_settings
    remove_sidecar_settings
  end

  test "an agent's address is its name and its person's handle, and mail to it reaches it" do
    assert_equal "marco.maya@agents.example", @marco.email_address

    assert receive(to: "marco.maya@agents.example", id: "m1@example.com").delivered?
    assert_equal [ "email:#{@marco.id}:m1@example.com" ], @submissions.map { it["requestId"] }
  end

  test "no agent may take another's address: its name has no dot, so mail to marco.maya@ reaches Maya's Marco" do
    other = @robin.agents.sole
    assert_not other.update(email_name: "marco.maya")
    assert_includes other.errors[:email_name], "may not have a dot"

    assert receive(to: "marco.maya@agents.example", id: "t1@example.com").delivered?
    assert_equal [ "email:#{@marco.id}:t1@example.com" ], @submissions.map { it["requestId"] }
  end

  test "an agent's name under another person's handle reaches nobody" do
    receive(to: "marco.robin@agents.example", id: "r1@example.com")
    assert_empty @submissions
  end

  test "a name no agent has, under a real handle, reaches nobody" do
    receive(to: "nobody.maya@agents.example", id: "n1@example.com")
    assert_empty @submissions
  end

  test "after its person changes their handle, mail to the old address and the new one both reach it" do
    @maya.update!(username: "maya-k")
    assert_equal "marco.maya-k@agents.example", @marco.reload.email_address

    receive(to: "marco.maya@agents.example", id: "old@example.com")
    receive(to: "marco.maya-k@agents.example", id: "new@example.com")
    assert_equal [ "email:#{@marco.id}:old@example.com", "email:#{@marco.id}:new@example.com" ], @submissions.map { it["requestId"] }
  end

  test "an agent whose person has no handle yet keeps the address it has today" do
    @maya.update_column(:username, nil)
    assert_equal "marco@agents.example", @marco.reload.email_address

    receive(to: "marco@agents.example", id: "bare@example.com")
    assert_equal [ "email:#{@marco.id}:bare@example.com" ], @submissions.map { it["requestId"] }
  end

  test "moved from marco-3 to marco.maya, mail to marco-3.maya@ still reaches it" do
    Agent.where(id: @marco.id).update_all(email_name: "marco-3")
    @marco.reload.update!(email_name: "marco.maya")
    assert_equal "marco.maya@agents.example", @marco.email_address

    receive(to: "marco-3.maya@agents.example", id: "old@example.com")
    receive(to: "marco.maya@agents.example", id: "new@example.com")
    assert_equal [ "email:#{@marco.id}:old@example.com", "email:#{@marco.id}:new@example.com" ], @submissions.map { it["requestId"] }
  end

  test "an agent the install names in bare_names sends from its name alone" do
    Rails.application.config.x.mail[:bare_names] = " Marco ,other"
    assert_equal "marco@agents.example", @marco.email_address

    sent = Mail.new(AgentMailer.message_from(@marco, to: [ "sam@example.com" ], subject: "Hi", body: "Hello.").encoded)
    assert_equal [ "marco@agents.example" ], sent.from
    other = @robin.agents.sole.tap { it.update_columns(email_name: "nina") }
    assert_equal "nina.robin@agents.example", other.email_address, "only the named agent drops its handle"
  end

  test "an agent the install names in bare_names takes mail at its name alone and at its name with its person's handle" do
    Rails.application.config.x.mail[:bare_names] = "marco"

    receive(to: "marco@agents.example", id: "bare@example.com")
    receive(to: "marco.maya@agents.example", id: "handle@example.com")
    assert_equal [ "email:#{@marco.id}:bare@example.com", "email:#{@marco.id}:handle@example.com" ], @submissions.map { it["requestId"] }
  end

  private
    def receive(to:, id:)
      receive_inbound_email_from_mail(from: "sam@example.com", to: to, subject: "Hi", body: "Hi.", message_id: id)
    end
end
