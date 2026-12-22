require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/email_test_helper"
require_relative "../../test_helpers/push_test_helper"
require_relative "../../test_helpers/voipms_test_helper"

# What a person hears about while away: an agent that needs them (a card
# starts waiting) and an agent that finished a reply. Nothing else, nothing
# without the install's keys or a device, and never a tool's arguments.
class Conversation::NotifiableTest < ActiveSupport::TestCase
  include AgentTestHelper
  include EmailTestHelper
  include PushTestHelper
  include VoipmsTestHelper
  include ActiveJob::TestHelper

  setup do
    install_email_settings
    install_push_settings
    @robin = create_user(name: "Robin", email: "member@example.com")
    @agent = @robin.agents.sole
    name_agent(@agent, "Iris")
    @conversation = create_conversation(@agent)
    subscribe(@robin)
  end
  teardown do
    remove_email_settings
    remove_push_settings
  end

  test "a card waiting on the person says the agent needs them, with the card's title and not the call's arguments" do
    send_email("c1")

    notice = sole_notice
    card = @conversation.invocations.sole
    assert_equal({ kind: "needs_you", level: "priority", title: "Iris needs you", body: "Allow send email?", url: "/conversations/#{@conversation.id}",
                   tag: "conversation-#{@conversation.id}", approval_url: "/approvals/#{card.id}", badge: 1,
                   conversation_id: @conversation.id, invocation_id: card.id, category: "APPROVAL",
                   version: Invocation::Card.new(card).version }, notice)
    assert_no_match(/hotel|Friday|Two nights/, notice.to_json)
    assert @conversation.reload.waiting?
  end

  # The notice's buttons (#78) offer only what the Watch's card offers: Allow
  # once on a small card, Decline on any other approval, each bound to the
  # card's version; nothing for a question, a sign-in or a payment.
  test "a small card's notice can be allowed once or declined; a long one only declined; a question has no buttons" do
    receive("forget_note", { "key" => "trip" }, call_id: "c1")
    small = sole_notice
    card = @conversation.invocations.sole
    assert_equal [ "APPROVAL", @conversation.id, card.id, Invocation::Card.new(card).version ],
      small.values_at(:category, :conversation_id, :invocation_id, :version)
    clear_enqueued_jobs

    receive("send_email", { "to" => [ "hotel@acme.example" ], "subject" => "Notes", "body" => "word " * 400 }, call_id: "c2")
    assert_not Invocation::Card.new(@conversation.invocations.find_by!(call_id: "c2")).small?
    assert_equal "NEEDS_YOU", sole_notice[:category]
    clear_enqueued_jobs

    receive("ask_person", { "question" => "Which hotel?" }, call_id: "c3")
    question = sole_notice
    assert_equal @conversation.id, question[:conversation_id]
    assert_nil question[:category]
    assert_nil question[:version]
  end

  # The phone and the Watch register the same names (ios/Shared/NoticeRoute.swift):
  # a category Rails sends that they don't know shows no buttons at all.
  test "the apps know each category by Rails' own name" do
    swift = Rails.root.join("ios/Shared/NoticeRoute.swift").read
    Conversation::Notifiable::Buttons.constants.each do |name|
      value = Conversation::Notifiable::Buttons.const_get(name)
      assert_includes swift, %(= "#{value}"), "#{name} should be #{value} in NoticeRoute.swift"
    end
  end

  test "a question says itself, the agent's words to the person" do
    receive("ask_person", { "question" => "Which hotel, the Larch or the Linden?" }, call_id: "c1")
    assert_equal "Which hotel, the Larch or the Linden?", sole_notice[:body]
  end

  test "a person with no device hears that the agent needs them by email, from the agent, with the way back" do
    @robin.push_subscriptions.delete_all
    ActionMailer::Base.deliveries.clear
    perform_enqueued_jobs(only: MailDeliveryJob) do
      receive("ask_person", { "question" => "Which hotel, the Larch or the Linden?" }, call_id: "c1")
    end

    assert_no_enqueued_jobs only: Push::DeliveryJob
    mail = ActionMailer::Base.deliveries.sole
    assert_equal [ @robin.email ], mail.to
    assert_equal "Iris <#{@agent.email_address}>", mail[:from].to_s
    assert_equal "Iris: Which hotel, the Larch or the Linden?", mail.subject
    assert_match "Which hotel, the Larch or the Linden?", mail.body.to_s

    ActionMailer::Base.deliveries.clear
    perform_enqueued_jobs(only: MailDeliveryJob) { send_email("c2") }
    assert_no_match(/hotel@acme|Two nights/, ActionMailer::Base.deliveries.sole.body.to_s)
  end

  # Headless first: an approval must reach its owner off the app, and a notice
  # can go unseen. With a device, an approval is mailed too only where the agent
  # is headless (Delivery): one with no confirmed cell, or one whose cell the card is too
  # big to text on an agent that texts cards. The mail links to the card
  # through the sign-in; a question or sign-in stays the device's.
  test "with a device, a headless owner is notified of an approval and mailed it with the sign-in link; a question only notified" do
    with_texting_agent do
      perform_enqueued_jobs(only: MailDeliveryJob) { send_email("c1") }
      assert_equal "needs_you", sole_notice[:kind]
      assert_equal [ [ @robin.email ] ], ActionMailer::Base.deliveries.map(&:to), "mailed too"
      body = ActionMailer::Base.deliveries.sole.body.decoded
      assert_includes body, "Answer here: #{approval_link(@conversation.invocations.sole)}"
      assert_no_match %r{approval_links}, body

      clear_enqueued_jobs
      ActionMailer::Base.deliveries.clear
      perform_enqueued_jobs(only: MailDeliveryJob) { receive("ask_person", { "question" => "Tea or coffee?" }, call_id: "c2") }
      assert_equal "needs_you", sole_notice[:kind]
      assert_empty ActionMailer::Base.deliveries
    end
  end

  # If I miss something (users.when_missed): Then text me texts what fits and mails what doesn't; App only keeps it in the app.
  test "with a device and a confirmed cell: on Then text me a card too big to text is mailed and a texted one isn't; on App only, it stays in the app" do
    with_texting_agent do
      ApprovalPhone.create!(user: @robin, agent: @agent, number: "6045550199", confirmed_at: Time.current, texts_agreed_at: Time.current)
      @robin.reload
      assert_no_enqueued_jobs(only: MailDeliveryJob) { send_email("small") }

      long = "Two nights at the Larch. " * 60
      perform_enqueued_jobs(only: MailDeliveryJob) { send_email("long", body: long) }
      assert_not Invocation::Card.new(@conversation.invocations.find_by!(call_id: "long")).small?
      assert_equal 1, ActionMailer::Base.deliveries.size, "too big to text, so mailed"

      @robin.update!(when_missed: "app")
      assert_no_enqueued_jobs(only: MailDeliveryJob) { send_email("long_no_texts", body: long) }
    end
  end

  # What she sees is the card in her inbox, with its way in, and no text.
  test "with a device and a confirmed cell, Then email me mails an approval, even one small enough to text, and texts none" do
    with_texting_agent do
      ApprovalPhone.create!(user: @robin, agent: @agent, number: "6045550199", confirmed_at: Time.current, texts_agreed_at: Time.current)
      @robin.update!(when_missed: "email")
      @agent.update_column(:texts_approvals, true)
      @conversation.agent.reload
      perform_enqueued_jobs(only: MailDeliveryJob) { send_email("small") }
      card = @conversation.invocations.find_by!(call_id: "small")
      assert Invocation::Card.new(card).small?, "small enough to text"
      mail = ActionMailer::Base.deliveries.sole
      assert_equal [ @robin.email ], mail.to
      assert_equal "Iris: #{card.card_title}", mail.subject
      assert_includes mail.body.decoded, "Answer here: #{approval_link(card)}"
      assert_empty ApprovalText.all, "and no text, whatever the agent's old switch"
      assert_equal "needs_you", sole_notice[:kind], "the app's notice first"
    end
  end

  # With no device signed in, App only still emails, said under it (Settings, Notifications).
  test "App only keeps an approval in the app while a device is notified, and mails it once none can be" do
    with_texting_agent do
      @robin.update!(when_missed: "app")
      assert_no_enqueued_jobs(only: MailDeliveryJob) { send_email("c1") }

      @robin.push_subscriptions.delete_all
      assert_enqueued_jobs(1, only: MailDeliveryJob) { send_email("c2") }
    end
  end

  test "with a device and no confirmed cell, an approval is mailed on Then text me, whatever the agent's old switch" do
    with_texting_agent do
      @agent.update_column(:texts_approvals, false)
      @conversation.agent.reload
      assert_nil @robin.approval_phone
      assert_enqueued_jobs(1, only: MailDeliveryJob) { send_email("c1") }
    end
  end

  test "with a device and a confirmed cell that agreed to no texts, an approval is mailed on Then text me, as with no cell" do
    with_texting_agent do
      @agent.update_column(:texts_approvals, false)
      @conversation.agent.reload
      ApprovalPhone.create!(user: @robin, agent: @agent, number: "6045550199", confirmed_at: Time.current)
      @robin.reload
      assert_enqueued_jobs(1, only: MailDeliveryJob) { send_email("c1") }
      assert_equal "needs_you", sole_notice[:kind], "the app's notice too"
    end
  end

  # Headless is the agent's Delivery, not its number. An agent
  # that isn't headless gives a card to her device alone: If I miss something sends it on only once no device gets it.
  test "with a device, an agent with a number that isn't headless keeps an approval in the app on Then email me: the notice, no mail, no text" do
    with_texting_agent(headless: false) do
      ApprovalPhone.create!(user: @robin, agent: @agent, number: "6045550199", confirmed_at: Time.current, texts_agreed_at: Time.current)
      @robin.update!(when_missed: "email")
      assert @agent.texts?
      assert_no_enqueued_jobs(only: MailDeliveryJob) { send_email("small") }
      assert_no_enqueued_jobs(only: MailDeliveryJob) { send_email("long", body: "Two nights at the Larch. " * 60) }
      assert_equal 2, notices_of_kind("needs_you").size, "the app's notice, for each"
      assert_empty ApprovalText.all
    end
  end

  test "with a device, an agent with a number that isn't headless texts no card on Then text me, and mails none" do
    with_texting_agent(headless: false) do
      ApprovalPhone.create!(user: @robin, agent: @agent, number: "6045550199", confirmed_at: Time.current, texts_agreed_at: Time.current)
      @robin.reload
      assert_no_enqueued_jobs(only: MailDeliveryJob) { send_email("small") }
      card = @conversation.invocations.find_by!(call_id: "small")
      assert Invocation::Card.new(card).small?, "small enough to text"
      assert_not ApprovalText.offered?(card, @robin)
      assert_empty ApprovalText.all, "no text to her cell"
      assert_no_enqueued_jobs(only: MailDeliveryJob) { receive("ask_person", { "question" => "Tea or coffee?" }, call_id: "q") }
      assert_empty ApprovalText.all, "nor a question"
    end
  end

  test "with no device, an agent that isn't headless sends a card on as If I miss something says: texted on Then text me, mailed on Then email me" do
    with_texting_agent(headless: false) do
      @robin.push_subscriptions.delete_all
      ApprovalPhone.create!(user: @robin, agent: @agent, number: "6045550199", confirmed_at: Time.current, texts_agreed_at: Time.current)
      @robin.reload
      send_email("texted")
      assert ApprovalText.exists?(invocation: @conversation.invocations.find_by!(call_id: "texted"), user: @robin), "texted"

      @robin.update!(when_missed: "email")
      assert_enqueued_jobs(1, only: MailDeliveryJob) { send_email("mailed") }
      assert_not ApprovalText.exists?(invocation: @conversation.invocations.find_by!(call_id: "mailed")), "and not texted"
    end
  end

  # What is sent goes by the devices she has as it's sent, not as it was queued (Delivery.sends_on?).
  test "a card queued while she had no device isn't sent once one gets notifications: neither its text nor its mail" do
    with_texting_agent(headless: false) do
      @robin.push_subscriptions.delete_all
      ApprovalPhone.create!(user: @robin, agent: @agent, number: "6045550199", confirmed_at: Time.current, texts_agreed_at: Time.current)
      @robin.reload
      forms = stub_voipms

      send_email("before")
      perform_enqueued_jobs(only: [ ApprovalTextJob, MailDeliveryJob ])
      assert_equal 1, texts_in(forms).size, "with no device, texted"
      assert_equal [ [ @robin.email ] ], ActionMailer::Base.deliveries.map(&:to), "and mailed"
      ActionMailer::Base.deliveries.clear

      send_email("queued")
      assert ApprovalText.exists?(invocation: @conversation.invocations.find_by!(call_id: "queued")), "queued with no device"
      subscribe(@robin)
      perform_enqueued_jobs(only: [ ApprovalTextJob, MailDeliveryJob ])
      assert_equal 1, texts_in(forms).size, "not texted once a device gets notifications"
      assert_empty ActionMailer::Base.deliveries, "nor mailed"

      ApprovalTextJob.perform_now(ApprovalText.find_by!(invocation: @conversation.invocations.find_by!(call_id: "before")), "yes")
      assert_equal [ "Got it. Iris is going ahead." ], texts_in(forms).drop(1), "a reply to her own text still goes"
    end
  end

  test "with a device, an agent with no number keeps its approvals in the app" do
    assert_not @agent.texts?
    assert_no_enqueued_jobs(only: MailDeliveryJob) { send_email("c1") }
    assert_equal "needs_you", sole_notice[:kind]
  end

  test "a person with no device is mailed the card itself: what it asks, that it waits, and the way to it" do
    @robin.push_subscriptions.delete_all
    ActionMailer::Base.deliveries.clear
    perform_enqueued_jobs(only: MailDeliveryJob) do
      receive("ask_person", { "question" => "Which hotel, the Larch or the Linden?" }, call_id: "c1")
      send_email("c2")
      receive("ask_person", { "question" => "Tea or coffee?", "wait" => false }, call_id: "c3")
      @conversation.invocations.create!(task_id: "7", call_id: "c4", tool_name: "ask_person", arguments: { "question" => "" },
        digest: "d", state: "awaiting_person", expires_at: 1.day.from_now)
    end

    question, sending, later, untitled = @conversation.invocations.order(:call_id)
    mails = ActionMailer::Base.deliveries.index_by { it.body.decoded[%r{/approvals/(\d+)}, 1].to_i }
    assert_equal [ question, sending, later, untitled ].map(&:id).sort, mails.keys.sort

    assert_equal "Iris: Which hotel, the Larch or the Linden?", mails[question.id].subject
    assert_equal "Which hotel, the Larch or the Linden?\nI’ll hold this until you answer.\nAnswer here: #{approval_link(question)}\nIris\n",
      mails[question.id].body.decoded.force_encoding("UTF-8")

    assert_equal "Iris: #{sending.card_title}", mails[sending.id].subject
    assert_equal "#{sending.card_title}\nI’ll hold this until you answer.\nAnswer here: #{approval_link(sending)}\nIris\n",
      mails[sending.id].body.decoded.force_encoding("UTF-8")

    assert_equal "Iris: Tea or coffee?", mails[later.id].subject
    assert_equal "Tea or coffee?\nAnswer when you can.\nAnswer here: #{approval_link(later)}\nIris\n",
      mails[later.id].body.decoded.force_encoding("UTF-8")

    assert_equal "Iris: one thing needs your answer", mails[untitled.id].subject
  end

  test "a finished reply says its opening words as plain text, under the agent's name" do
    @conversation.update!(status: "running", execution_status: "running")
    turn("user", "Book Lisbon", 1)
    turn("assistant", "**Booked** the [Friday flight](https://flights.example.com/1) to Lisbon. #{"It leaves at nine. " * 10}", 2)

    @conversation.settle(execution: "idle")

    notice = sole_notice
    assert_equal [ "reply", "Iris", "REPLY", @conversation.id ], notice.values_at(:kind, :title, :category, :conversation_id)
    assert_equal "Booked the Friday flight to Lisbon. It leaves at nine.", notice[:body].first(54)
    assert_operator notice[:body].length, :<=, Conversation::Notifiable::NOTICE_WORDS
    assert_no_match(/flights\.example/, notice[:body])
    assert_equal 0, notice[:badge]
  end

  # #82: a card waiting on the person is priority, sounding even on the Watch;
  # a reply is regular, quiet. An agent its person lowered sends its cards as
  # regular too.
  test "a card's notice is priority and a reply's regular, until the person lowers the agent" do
    send_email("c1")
    assert_equal "priority", sole_notice[:level]
    clear_enqueued_jobs

    @conversation.update!(status: "running", execution_status: "running")
    turn("assistant", "Booked.", 5)
    @conversation.settle(execution: "idle")
    assert_equal "regular", sole_notice[:level]
    clear_enqueued_jobs

    @agent.update!(priority_notifications: false)
    receive("ask_person", { "question" => "Which hotel?" }, call_id: "c2")
    assert_equal [ "needs_you", "regular" ], sole_notice.values_at(:kind, :level)
  end

  test "no notice for a run that said nothing to the person, for one still calling tools, or for the person's own message" do
    @conversation.update!(status: "running", execution_status: "running")
    turn("user", "Check the inbox for anything new", 1)
    @conversation.settle(execution: "idle")

    @conversation.update!(status: "running", execution_status: "running")
    turn("assistant", "Looking.", 2, tool_calls: [ { "id" => "t1", "name" => "list_notes", "arguments" => {} } ])
    @conversation.settle(execution: "idle")

    @conversation.update!(status: "running", execution_status: "running")
    turn("assistant", "", 3)
    @conversation.settle(execution: "idle")

    assert_no_enqueued_jobs(only: Push::DeliveryJob) do
      @conversation.update!(status: "idle", execution_status: "idle")
      turn("user", "Thanks", 4)
      @conversation.settle(execution: "running")
    end
    assert_enqueued_jobs 0, only: Push::DeliveryJob
  end

  test "a run that stops with an error says so once, from the kind of failure, and opens the thread; idle after it says nothing" do
    @conversation.update!(status: "running", execution_status: "running", failure: "rate_limited")
    turn("assistant", "Booked.", 1)
    @conversation.settle(execution: "error")
    @conversation.settle(execution: "error")
    @conversation.settle(execution: "idle")

    assert_equal({ kind: "error", level: "regular", title: "Iris", body: "Stopped: the model’s usage limit is reached. Try again later, or switch subscription in settings.",
                   url: "/conversations/#{@conversation.id}", tag: "conversation-#{@conversation.id}", conversation_id: @conversation.id, badge: 0 }, sole_notice)
  end

  test "an error's notice is each member's own line: the owner's to the owner, a member's to a member" do
    club = Workspace.create!(name: "Book club").tap { it.memberships.create!(user: @robin, role: "owner") }
    sam = create_user(name: "Sam").tap { club.memberships.create!(user: it, role: "member") }
    subscribe(sam, endpoint: "#{PushTestHelper::ENDPOINT}-sam")
    conversation = create_conversation(@robin.start_agent("Wren", workspace: club), durable_id: "13")
    conversation.update!(status: "running", execution_status: "running", failure: "credential_missing")
    I18n.backend.store_translations(:en, failure: { credential_missing: { owner: "the owner’s words.", member: "a member’s words." } })
    conversation.settle(execution: "error")

    told = notices.map { ActiveJob::Arguments.deserialize(it["arguments"]).then { |user, payload| [ user, payload[:body] ] } }
    assert_equal [ [ @robin, "Stopped: the owner’s words." ], [ sam, "Stopped: a member’s words." ] ].sort_by { it.first.id }, told.sort_by { it.first.id }
  ensure
    I18n.reload!
  end

  # A flaky model fails, something starts another run, and it fails again:
  # one notice until a run ends well or the person writes.
  test "an error is told once until something goes right: again only after a good run, or the person's own message" do
    install_sidecar_settings
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return(status: 202, body: { id: 1 }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({})).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    @conversation.update!(failure: "rate_limited")
    fail_again = -> { @conversation.settle(execution: "running"); @conversation.settle(execution: "error") }

    fail_again.()
    fail_again.()
    @conversation.receive("Any news?", from: "maya@example.com", via: "Email", answer: "Reply.", request_id: "e-1")
    @conversation.settle(execution: "error")
    assert_equal 1, notices.size, "error, running, error, and mail between: one notice"

    @conversation.settle(execution: "running")
    @conversation.settle(execution: "idle")
    fail_again.()
    assert_equal 2, notices.size, "a run that ended well, then an error: told again"

    @conversation.submit("Try again", request_id: "m-1")
    @conversation.settle(execution: "error")
    assert_equal 3, notices.size, "the person wrote, then an error: told again"
  ensure
    remove_sidecar_settings
  end

  # The owner texts her assistant, the turn fails, she texts again and it fails again: she hears both. Only her own
  # words start a new telling; someone else's mail or text between failures doesn't.
  test "a repeat failure in the same thread still reaches the owner, when her own text or mail starts the turn" do
    install_sidecar_settings
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return(status: 202, body: { id: 1 }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({})).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    @conversation.update!(failure: "rate_limited")
    @conversation.settle(execution: "running")
    @conversation.settle(execution: "error")
    assert_equal 1, notices.size, "the first failure is told"

    @conversation.receive("Still there?", from: "+15550100", via: "Text", request_id: "t-1", from_person: true)
    @conversation.settle(execution: "error")
    assert_equal 2, notices.size, "her text failed again, and she is told again"

    @conversation.receive("Any news?", from: "dana@example.com", via: "Email", request_id: "e-2")
    @conversation.settle(execution: "error")
    assert_equal 2, notices.size, "someone else's mail between failures is not hers"

    @conversation.receive("Try once more", from: "maya@example.com", via: "Email", request_id: "e-3", owners_own: true)
    @conversation.settle(execution: "error")
    assert_equal 3, notices.size, "her own mail, verified as hers, failed again: told again"
  ensure
    remove_sidecar_settings
  end

  # A failure the app doesn't know by name may carry anything: a provider's
  # message, a path, a key. The notice lands on a lock screen.
  test "an error the app has no words for says only that it stopped, never the failure itself" do
    raw = "provider_said: 401 sk-ant-api03-secret for /home/agent/notes.md"
    @conversation.update!(status: "running", execution_status: "running", failure: raw)
    @conversation.settle(execution: "error")

    notice = sole_notice
    assert_equal "Stopped before finishing. Open the conversation to see why.", notice[:body]
    # The link and tag name the conversation by its id, which may itself be 401.
    assert_equal "/conversations/#{@conversation.id}", notice[:url]
    assert_no_match(/401|sk-ant|secret|notes|provider/, notice.except(:url, :tag, :conversation_id).to_json)
  end

  test "nothing is queued without the install's keys, or without a device" do
    with_setting(:web_push, :private_key, nil) { send_email("c1") }
    @robin.push_subscriptions.delete_all
    send_email("c2")
    assert_enqueued_jobs 0, only: Push::DeliveryJob
  end

  test "each card starting or stopping waiting re-broadcasts the badge; working does not" do
    card = nil
    assert_turbo_stream_broadcasts([ @robin, :badge ], count: 1) { card = waiting_card("c1") }
    assert_equal 1, @robin.needs_you_count
    assert_turbo_stream_broadcasts([ @robin, :badge ], count: 1) { waiting_card("c2") }
    assert_equal 2, @robin.needs_you_count
    assert_empty capture_turbo_stream_broadcasts([ @robin, :badge ]) { @conversation.settle(execution: "running") }
    assert_turbo_stream_broadcasts([ @robin, :badge ], count: 1) { card.update!(state: "denied") }
    assert_empty capture_turbo_stream_broadcasts([ @robin, :badge ]) { @conversation.settle(execution: "idle") }
    assert_equal 1, @robin.needs_you_count
  end

  test "a reply is told when the agent's run ends, even while a helper's card still waits on the person" do
    @conversation.settle(execution: "running")
    @conversation.invocations.create!(task_id: "7", call_id: "h/c1", tool_name: "ask_person", arguments: { "question" => "Which?" },
      digest: "d", state: "awaiting_person", expires_at: 1.hour.from_now)
    turn("user", "Book Lisbon", 1)
    turn("assistant", "Booked.", 2)
    clear_enqueued_jobs

    @conversation.settle(execution: "idle")

    assert @conversation.reload.waiting?
    assert_equal [ "reply", "Booked." ], sole_notice.values_at(:kind, :body)
  end

  test "the badge counts the cards Needs you lists: every one waiting on the person in each of their workspaces, not someone else's" do
    waiting_card("c1")
    waiting_card("c2", expires_at: 1.minute.ago)
    club = Workspace.create!(name: "Book club")
    club.memberships.create!(user: @robin, role: "owner")
    waiting_card("c3", conversation: create_conversation(@robin.start_agent("Wren", workspace: club), durable_id: "13"))
    waiting_card("c4", conversation: create_user(name: "Sam").conversations.sole)

    assert_equal 2, @robin.needs_you_count
    assert_equal @robin.needs_you.size, @robin.needs_you_count
    assert_equal %w[ c1 c3 ], @robin.needs_you.map(&:call_id)
  end

  private
    def waiting_card(call_id, conversation: @conversation, expires_at: 1.hour.from_now)
      conversation.invocations.create!(task_id: "7", call_id: call_id, tool_name: "ask_person", arguments: { "question" => "Which?" },
        digest: "d", state: "awaiting_person", expires_at: expires_at)
    end

    def notices = enqueued_jobs.select { it["job_class"] == "Push::DeliveryJob" && it["arguments"].last["kind"] == "error" }

    def sole_notice
      jobs = enqueued_jobs.select { it["job_class"] == "Push::DeliveryJob" }
      assert_equal 1, jobs.size, "one notice"
      ActiveJob::Arguments.deserialize(jobs.sole["arguments"]).then { |user, payload| assert_equal @robin, user; payload }
    end

    def turn(role, content, entry_id, tool_calls: [])
      @conversation.messages.create!(entry_key: "e#{entry_id}", entry_id: entry_id, role: role, content: content, tool_calls: tool_calls)
    end

    def receive(tool, arguments, call_id:)
      payload = invocation_payload(@conversation, tool: tool, arguments: arguments, call_id: call_id)
      Invocation.receive(@conversation, task_id: payload[:taskId], call_id: call_id, tool: tool, arguments: arguments, digest: payload[:digest])
    end

    def approval_link(card) = "http://example.com/approvals/#{card.id}"

    def send_email(call_id, body: "Two nights.") = receive("send_email", { "to" => [ "hotel@acme.example" ], "subject" => "Friday", "body" => body }, call_id: call_id)

    def notices_of_kind(kind)
      enqueued_jobs.select { it["job_class"] == "Push::DeliveryJob" }.map { ActiveJob::Arguments.deserialize(it["arguments"]).last }
        .select { it[:kind] == kind }
    end

    # An agent with a number on the install's voip.ms account, headless (Delivery) unless said otherwise.
    def with_texting_agent(headless: true)
      install_voipms_settings
      @agent.update_columns(phone_number: "6475550123", delivery: (Delivery::HEADLESS if headless))
      @robin.update!(when_missed: "text")
      @conversation.agent.reload
      ActionMailer::Base.deliveries.clear
      yield
    ensure
      remove_voipms_settings
    end
end
