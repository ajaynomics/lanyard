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

  test "an agent made with its handle that the install names in bare_names sends from its name alone" do
    Agent.where(id: @marco.id).update_all(email_name: "marco.maya")
    Rails.application.config.x.mail[:bare_names] = "marco"
    assert_equal "marco@agents.example", @marco.reload.email_address

    sent = Mail.new(AgentMailer.message_from(@marco, to: [ "sam@example.com" ], subject: "Hi", body: "Hello.").encoded)
    assert_equal [ "marco@agents.example" ], sent.from
  end

  test "an agent made with its handle that the install names in bare_names takes mail at its name alone, and still at its long form" do
    Agent.where(id: @marco.id).update_all(email_name: "marco.maya")
    Rails.application.config.x.mail[:bare_names] = "marco"

    receive(to: "marco@agents.example", id: "bare@example.com")
    receive(to: "marco.maya@agents.example", id: "long@example.com")
    assert_equal [ "email:#{@marco.id}:bare@example.com", "email:#{@marco.id}:long@example.com" ], @submissions.map { it["requestId"] }
  end

  test "a name alone that another agent already holds stays that agent's, and the one made with its handle keeps its long form" do
    Agent.where(id: @marco.id).update_all(email_name: "marco.maya")
    robins = @robin.agents.sole
    robins.update_columns(email_name: "marco")
    Rails.application.config.x.mail[:bare_names] = "marco"

    assert_equal "marco.maya@agents.example", @marco.reload.email_address
    receive(to: "marco@agents.example", id: "held@example.com")
    assert_equal [ "email:#{robins.id}:held@example.com" ], @submissions.map { it["requestId"] }
  end

  test "two agents made with their handles under one listed name each keep their long form" do
    Agent.where(id: @marco.id).update_all(email_name: "marco.maya")
    @robin.agents.sole.update_columns(email_name: "marco.robin")
    Rails.application.config.x.mail[:bare_names] = "marco"

    assert_equal "marco.maya@agents.example", @marco.reload.email_address
  end

  test "a name alone reaches nobody unless the install names it, or when it names two agents" do
    Agent.where(id: @marco.id).update_all(email_name: "marco.maya")
    receive(to: "marco@agents.example", id: "unnamed@example.com")
    assert_empty @submissions

    @robin.agents.sole.update_columns(email_name: "marco.robin")
    Rails.application.config.x.mail[:bare_names] = "marco"
    receive(to: "marco@agents.example", id: "two@example.com")
    assert_empty @submissions
  end

  test "a bare name with an underscore matches only that literal name, never as a LIKE wildcard" do
    Agent.where(id: @marco.id).update_all(email_name: "ops_bot.maya")
    @robin.agents.sole.update_columns(email_name: "opsxbot.robin")
    Rails.application.config.x.mail[:bare_names] = "ops_bot"

    assert_equal "ops_bot@agents.example", @marco.reload.email_address
    assert_equal @marco, Agent.addressed_by_bare_name("ops_bot")
    receive(to: "ops_bot@agents.example", id: "underscore@example.test")
    assert_equal [ "email:#{@marco.id}:underscore@example.test" ], @submissions.map { it["requestId"] }

    # Without ops_bot.maya, opsxbot.robin must never match ops_bot or a % pattern.
    Agent.where(id: @marco.id).update_all(email_name: "other.maya")
    assert_nil Agent.addressed_by_bare_name("ops_bot")
    Rails.application.config.x.mail[:bare_names] = "ops%bot"
    assert_nil Agent.addressed_by_bare_name("ops%bot")
  end

  # In a self-serve workspace an address is always its name under its
  # person's handle (Agent#address_under_handle?). Its name alone, saved before (a starter made at sign-in, before its
  # person had a handle) or since, reaches nobody, and takes no name the install hands out alone.
  test "in a self-serve workspace, mail to an agent's name alone never reaches it; its name under its person's handle does" do
    @marco.workspace.update!(self_serve: true)
    assert_equal "marco.maya@agents.example", @marco.reload.email_address

    receive(to: "marco@agents.example", id: "bare@example.com")
    receive(to: "marco.maya@agents.example", id: "handle@example.com")
    assert_equal [ "email:#{@marco.id}:handle@example.com" ], @submissions.map { it["requestId"] }
  end

  test "a self-serve sign-up that stops before its person picks a handle takes no address, and its name alone reaches nobody" do
    @marco.workspace.update!(self_serve: true)
    @maya.update_column(:username, nil)
    assert_nil @marco.reload.email_address, "no address until its person has a handle"

    receive(to: "marco@agents.example", id: "bare@example.com")
    assert_empty @submissions

    @maya.update_column(:username, "maya")
    assert_equal "marco.maya@agents.example", @marco.reload.email_address, "its address follows the handle, with its name unchanged"
    assert_equal "marco", @marco.email_name
  end

  # With no address yet, its mail goes from the install's own From, in one place
  # (ApplicationMailer), and its welcome names no address.
  test "a self-serve agent with no address yet writes from the install's own address, and its welcome names none" do
    @marco.workspace.update!(self_serve: true)
    @maya.update_column(:username, nil)
    install = Mail::Address.new(DurableAssistants.config(:app, :mailer_from)).address
    assert install.present?

    sent = Mail.new(AgentMailer.message_from(@marco.reload, to: [ "sam@example.com" ], subject: "Hi", body: "Hello.").encoded)
    assert_equal [ install ], sent.from

    welcome = WelcomeMailer.welcome(@maya, @marco)
    assert_equal [ install ], Mail.new(welcome.encoded).from
    assert_no_match(/or email/, welcome.text_part&.decoded || welcome.body.decoded)
  end

  test "a self-serve agent saved with a name the install hands out alone takes neither that name nor the agent's who has it" do
    @marco.workspace.update!(self_serve: true)
    @maya.update_column(:username, nil)
    robins = @robin.agents.sole.tap { it.update_columns(email_name: "marco.robin") }
    Rails.application.config.x.mail[:bare_names] = "marco"

    assert_equal "marco@agents.example", robins.email_address
    receive(to: "marco@agents.example", id: "listed@example.com")
    assert_equal [ "email:#{robins.id}:listed@example.com" ], @submissions.map { it["requestId"] }
  end

  test "a self-serve agent may not be given its name alone; one outside self-serve still may, where the install hands it out alone" do
    @marco.workspace.update!(self_serve: true)
    %w[ support jane ].each do |bare|
      assert_not @marco.update(email_name: bare), bare
      assert_includes @marco.errors[:email_name], "must end in .maya", bare
    end
    assert @marco.update(email_name: "support.maya")

    robins = @robin.agents.sole
    Rails.application.config.x.mail[:bare_names] = "help"
    assert robins.update(email_name: "help"), "Lanyard's names alone, untouched"
    assert_equal "help@agents.example", robins.email_address
  end

  test "bare-name lookup folds case the same way on SQLite and PostgreSQL" do
    Agent.where(id: @marco.id).update_all(email_name: "ops_bot.maya")
    Rails.application.config.x.mail[:bare_names] = "Ops_Bot"

    assert_equal @marco, Agent.addressed_by_bare_name("Ops_Bot")
    receive(to: "Ops_Bot@agents.example", id: "mixed-case@example.test")
    assert_equal [ "email:#{@marco.id}:mixed-case@example.test" ], @submissions.map { it["requestId"] }
  end

  private
    def receive(to:, id:)
      receive_inbound_email_from_mail(from: "sam@example.com", to: to, subject: "Hi", body: "Hi.", message_id: id)
    end
end
