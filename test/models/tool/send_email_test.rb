require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/email_test_helper"

class Tool::SendEmailTest < ActiveSupport::TestCase
  # A mail server that refuses every message, as a busy one does.
  class BusyServer
    cattr_accessor :attempts, default: 0
    def initialize(*) = nil
    def deliver!(*) = (self.class.attempts += 1) && raise(Net::SMTPServerBusy, "421 try later")
  end

  include AgentTestHelper
  include EmailTestHelper
  include ActiveJob::TestHelper
  include ActionMailer::TestHelper

  setup do
    ActionMailer::Base.deliveries.clear
    install_email_settings
    @alice = create_user(name: "Alice")
    @agent = @alice.agents.sole
    Agent.where(id: @agent.id).update_all(name: "Travel", email_name: "travel")
    @agent.reload
    @conversation = create_conversation(@agent)
  end

  teardown { remove_email_settings }

  test "an agent has it only where the install has email" do
    assert_includes @agent.conversation.definition[:tools].pluck(:name), "send_email"
    with_setting(:mail, :domain, nil) do
      assert_not_includes @agent.reload.conversation.definition[:tools].pluck(:name), "send_email"
      assert_nil @agent.email_address
    end
  end

  test "mail to the install's own people goes at once, from the agent's address, in the thread it answers" do
    outcome = run_call("c1", "to" => [ "alice@example.com" ], "subject" => "Re: Trip", "body" => "Booked.", "in_reply_to" => "abc@example.com")

    assert_equal [ "alice@example.com" ], outcome[:result][:sent]
    mail = ActionMailer::Base.deliveries.sole
    assert_equal [ "travel@agents.example" ], mail.from
    assert_equal "Travel <travel@agents.example>", mail[:from].to_s
    assert_equal "Re: Trip", mail.subject
    assert_equal "abc@example.com", mail.in_reply_to
    assert_equal "abc@example.com", mail.references
    assert_equal "Booked.", mail.text_part.decoded
  end

  test "an opted-in SMTP reply renders Markdown and keeps the exact plain text" do
    body = "\r\n\n**Café**  \r\nNext line.\n\n- One\r- Two\n\n1. First\r\n2. Second\n\n" \
      "https://example.com and reader@example.com\n\n| Item | Count |\n| :--- | ---: |\n| Tea | 2 |\n\n" \
      "<script>not in the HTML</script>\n\n![photo](https://example.com/photo.png)\n" \
      "[relative](/local) [network](//example.com) [other](ftp://example.com) [broken](https:elsewhere)\n\n" \
      "<span class=\"extra\" id=\"extra\">raw</span> *emphasis* `code`\n\n"
    arguments = { "to" => [ "alice@example.com" ], "subject" => "Re: Trip", "body" => body,
      "format" => "markdown", "in_reply_to" => "abc@example.com" }
    outcome = run_call("markdown", arguments)
    assert_equal false, outcome[:isError], outcome.dig(:result, :error)
    assert_equal [ "alice@example.com" ], outcome.dig(:result, :sent)

    mail = Mail.read_from_string(ActionMailer::Base.deliveries.sole.encoded)
    assert_equal [ "abc@example.com", "abc@example.com" ], [ mail.in_reply_to, mail.references ]
    assert_equal "multipart/alternative", mail.mime_type
    assert_equal body.b, mail.text_part.decoded.b

    html = Nokogiri::HTML5.fragment(mail.html_part.decoded.force_encoding(Encoding::UTF_8))
    assert_equal "Café", html.at_css("p > strong")&.text
    assert html.at_css("p > br")
    assert_equal [ "One", "Two" ], html.css("ul > li").map(&:text)
    assert_equal [ "First", "Second" ], html.css("ol > li").map(&:text)
    assert_equal [ "https://example.com", "mailto:reader@example.com" ], html.css("a[href]").map { it["href"] }
    assert_equal [ "Item", "Count" ], html.css("table > thead > tr > th").map(&:text)
    assert_equal [ "Tea", "2" ], html.css("table > tbody > tr > td").map(&:text)
    assert_empty html.css("script, img, span, em, code")
    assert_equal [ "href" ], html.css("*").flat_map { it.attribute_nodes.map(&:name) }.uniq
    refute_includes html.text, "not in the HTML"
  end

  test "only markdown is accepted as an explicit format, and omitting it keeps plain-text styling" do
    body = "**Booked.**"
    arguments = { "to" => [ "alice@example.com" ], "subject" => "Trip", "body" => body }
    outcome = run_call("html", arguments.merge("format" => "html"))
    assert outcome[:isError]
    assert_match %r{/format}, outcome.dig(:result, :error)
    assert_empty ActionMailer::Base.deliveries
    assert_equal [ "alice@example.com" ], run_call("default", arguments).dig(:result, :sent)
    mail = Mail.read_from_string(ActionMailer::Base.deliveries.sole.encoded)
    assert_equal body, mail.text_part.decoded
    assert_equal "<p>**Booked.**</p>", mail.html_part.decoded
  end

  # Sending hours are gone ("No quiet hours"). Mail held before the deploy that removed them goes on the next
  # sweep, whatever time it was held for, and the agent is told once. Removed in the deploy after 0 held or sending.
  test "mail held before sending hours went goes on the next sweep, though held for later, and the agent is told once" do
    install_sidecar_settings
    told = stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return(status: 202, body: { id: 1 }.to_json)
    stub_request(:get, %r{#{SIDECAR}/v1/conversations/12}).to_return(body: { status: "idle", entries: [], cursor: nil, more: false }.to_json)
    arguments = { "to" => [ "hotel@example.net" ], "subject" => "Booking", "body" => "Two nights." }
    assert_equal "waiting", receive("send_email", arguments, call_id: "held")[:status]
    invocation = @conversation.invocations.sole
    invocation.approve!(by: @alice)
    invocation.update_columns(state: "succeeded", result: { "held" => [ "hotel@example.net" ] })
    held = HeldEmail.create!(conversation: @conversation, invocation: invocation, send_at: 1.day.from_now)

    perform_enqueued_jobs(only: HeldEmailReportJob) { 2.times { HeldEmailSweepJob.perform_now } }

    assert held.reload.sent?
    assert_equal [ "hotel@example.net" ], ActionMailer::Base.deliveries.sole.to
    assert_requested told, times: 1
  ensure
    remove_sidecar_settings
  end

  test "mail to anyone else waits for the person, and goes only once they allow it" do
    arguments = { "to" => [ "alice@example.com", "hotel@example.net" ], "subject" => "Booking", "body" => "Two nights." }
    assert_equal "waiting", receive("send_email", arguments, call_id: "c1")[:status]
    assert_empty ActionMailer::Base.deliveries

    @conversation.invocations.find_by!(call_id: "c1").approve!(by: @alice)
    run_call("c1", arguments)
    assert_equal [ "alice@example.com", "hotel@example.net" ], ActionMailer::Base.deliveries.sole.to
  end

  test "an outside address in Cc or Bcc alone makes it wait for the person, and the card shows every recipient" do
    %w[ cc bcc ].each do |field|
      arguments = { "to" => [ "alice@example.com" ], field => [ "lee@example.net" ], "subject" => "Chase", "body" => "Any news?" }
      assert_equal "waiting", receive("send_email", arguments, call_id: "w-#{field}")[:status], field
      invocation = @conversation.invocations.find_by!(call_id: "w-#{field}")
      assert_equal [ "alice@example.com", "lee@example.net" ], invocation.recipients
      assert_equal [ "alice@example.com" ], invocation.details["to"]
      assert_equal [ "lee@example.net" ], invocation.details[field]
      assert_includes Invocation::Card.new(invocation).as_json.to_json, "lee@example.net"
    end
    assert_empty ActionMailer::Base.deliveries
  end

  test "allowed, To, Cc and Bcc go as the card showed them" do
    arguments = { "to" => [ "pat@example.net" ], "cc" => [ "lee@example.net" ], "bcc" => [ "alice@example.com" ],
                  "subject" => "Chase", "body" => "Any news?" }
    assert_equal "waiting", receive("send_email", arguments, call_id: "c1")[:status]
    @conversation.invocations.find_by!(call_id: "c1").approve!(by: @alice)
    outcome = run_call("c1", arguments)

    assert_equal [ "pat@example.net" ], outcome[:result][:sent]
    mail = ActionMailer::Base.deliveries.sole
    assert_equal [ "pat@example.net" ], mail.to
    assert_equal [ "lee@example.net" ], mail.cc
    assert_equal [ "alice@example.com" ], mail.bcc
  end

  test "an Always for one recipient doesn't cover another added in Cc or Bcc" do
    @agent.permissions.create!(tool_name: "send_email", recipient: "pat@example.net", granted_by: @alice)
    alone = { "to" => [ "pat@example.net" ], "subject" => "Chase", "body" => "Any news?" }
    assert_equal "done", run_call("c1", alone)[:status]
    %w[ cc bcc ].each do |field|
      more = alone.merge(field => [ "lee@example.net" ], "subject" => "Chase, #{field}")
      assert_equal "waiting", receive("send_email", more, call_id: "c-#{field}")[:status], field
    end
    assert_equal 1, ActionMailer::Base.deliveries.size
  end

  test "Cc and Bcc are checked as To is: plain addresses, ten at most" do
    [ { "cc" => [ "Lee <lee@example.net>" ] }, { "bcc" => Array.new(11) { "p#{it}@example.com" } } ].each_with_index do |extra, index|
      outcome = run_call("bad#{index}", { "to" => [ "alice@example.com" ], "subject" => "Chase", "body" => "Any news?" }.merge(extra))
      assert outcome[:isError], extra.inspect
    end
    assert_empty ActionMailer::Base.deliveries
  end

  test "a mail server's error fails the call once, and nothing is sent again" do
    arguments = { "to" => [ "alice@example.com" ], "subject" => "Trip", "body" => "Booked." }
    ActionMailer::Base.add_delivery_method :busy, BusyServer
    AgentMailer.delivery_method = :busy
    outcome = run_call("c1", arguments)

    assert_equal "failed", @conversation.invocations.find_by!(call_id: "c1").state
    assert_match(/send_email failed \(Net::SMTPServerBusy\)/, outcome[:result][:error])
    assert outcome[:isError]
    travel Invocation::RUN_LIMIT + 1.minute do
      assert_equal outcome, run_call("c1", arguments)
    end
    assert_equal 1, BusyServer.attempts
  ensure
    AgentMailer.delivery_method = :test
  end

  test "a reply to a client sent as a new email is refused, naming the mail to answer" do
    received_mail("li-1@example.test", subject: "2600675 - 102 Pearl St")
    [ "Re: 2600675 - 102 Pearl St", "RE: Fwd:  2600675 - 102 pearl st " ].each_with_index do |subject, index|
      outcome = run_call("new-#{index}", "to" => [ "li@example.test" ], "subject" => subject, "body" => "Done.")
      assert outcome[:isError], subject
      assert_match(/in_reply_to li-1@example\.test.*new_thread: true/m, outcome[:result][:error])
    end
    outcome = run_call("outside", "to" => [ "pat@example.net" ], "cc" => [ "Li@example.test" ], "subject" => "Re: 2600675 - 102 Pearl St", "body" => "Done.")
    assert outcome[:isError], "refused before the person is asked"
    assert_empty ActionMailer::Base.deliveries
  end

  test "a follow-up to mail it sent is refused too, naming what it sent" do
    sent = run_call("first", "to" => [ "li@example.test" ], "subject" => "Quote", "body" => "Attached.")[:result][:messageId]
    outcome = run_call("again", "to" => [ "li@example.test" ], "subject" => "Re: Quote", "body" => "Any news?")
    assert_match "in_reply_to #{sent}", outcome[:result][:error]
  end

  test "with in_reply_to, or new_thread, it goes" do
    received_mail("li-1@example.test", subject: "2600675 - 102 Pearl St")
    reply = { "to" => [ "li@example.test" ], "subject" => "Re: 2600675 - 102 Pearl St", "body" => "Done." }
    assert_equal "done", run_call("reply", reply.merge("in_reply_to" => "li-1@example.test"))[:status]
    assert_equal "done", run_call("fresh", reply.merge("new_thread" => true))[:status]
    assert_equal 2, ActionMailer::Base.deliveries.size
  end

  test "mail over 30 days old, or with no one in common, doesn't hold it up" do
    received_mail("old@example.test", subject: "2600675 - 102 Pearl St", at: 31.days.ago)
    received_mail("other@example.test", subject: "2600675 - 102 Pearl St", from: "Sam <sam@example.test>")
    outcome = run_call("c1", "to" => [ "li@example.test" ], "subject" => "Re: 2600675 - 102 Pearl St", "body" => "Done.")
    assert_equal "done", outcome[:status]
  end

  # Jane's reply to her owner, sent with send_email, waited on a card
  # (invocation 45): only a member's own thread goes unasked.
  test "a reply to someone outside her people, a member with another recipient, or another thread, still waits" do
    @agent.workspace.contact_routes.create!(contact: "maya@example.com", agent: @agent)
    wrote_in("maya@example.com", "m1@example.com")
    reply = { "subject" => "Re: Trip", "body" => "Booked.", "in_reply_to" => "m1@example.com" }
    assert carded?("routed", reply.merge("to" => [ "maya@example.com" ])), "a routed contact is no member"

    wrote_in("alice@example.com", "a1@example.com")
    reply["in_reply_to"] = "a1@example.com"
    assert carded?("to", reply.merge("to" => [ "alice@example.com", "lee@example.net" ]))
    %w[ cc bcc ].each do |field|
      assert carded?(field, reply.merge("to" => [ "alice@example.com" ], field => [ "lee@example.net" ])), field
    end
    assert carded?("thread", reply.merge("to" => [ "alice@example.com" ], "in_reply_to" => "m1@example.com")),
      "another thread"
    assert carded?("new", reply.merge("to" => [ "alice@example.com" ]).except("in_reply_to"))
    assert_empty ActionMailer::Base.deliveries

    assert_equal "done", receive("send_email", reply.merge("to" => [ "alice@example.com" ]), call_id: "own").then {
      perform_enqueued_jobs(only: InvocationCallJob)
      receive("send_email", reply.merge("to" => [ "alice@example.com" ]), call_id: "own")
    }[:status]
    assert_equal [ "alice@example.com" ], ActionMailer::Base.deliveries.sole.to
  end

  private
    # Whether the call waits on a card for the person.
    def carded?(call_id, arguments)
      receive("send_email", arguments, call_id: call_id)
      @conversation.invocations.find_by!(call_id: call_id).awaiting_person?
    end

    # Mail that came in, as Conversation#receive keeps it, with where her answer goes back (Conversation::AnswerBack.to).
    def wrote_in(from, message_id)
      @conversation.submissions.create!(request_id: "email:#{@agent.id}:#{message_id}", input_digest: "d", payload_digest: "d", definition_digest: "d",
        answer_back: { "via" => "Email", "to" => from, "subject" => "Trip", "message_id" => message_id })
    end

    # Mail from a client as the thread records it (ReceivedMail, Conversation.received).
    def received_mail(message_id, subject:, from: "Li Chen <li@example.test>", at: Time.current)
      text = "Subject: #{subject}\nDate: #{at.rfc2822}\nTo: Travel <travel@agents.example>\n\nPlease confirm."
      @conversation.messages.create!(entry_key: message_id, entry_id: @conversation.messages.count + 1, role: "user", created_at: at,
        request_id: "email:#{@agent.id}:#{message_id}", sender: from, content: Conversation.received(text, from: from, via: "Email",
          answer: "To reply, use send_email to #{from} with in_reply_to #{message_id}; ending your turn does not reply."))
    end

    def receive(tool, arguments, call_id:)
      payload = invocation_payload(@conversation, tool: tool, arguments: arguments, call_id: call_id)
      Invocation.receive(@conversation, task_id: payload[:taskId], call_id: call_id, tool: tool,
        arguments: arguments, digest: payload[:digest]).deep_symbolize_keys
    end

    # An outside call runs from a job once claimed; the replay then reads its result.
    def run_call(call_id, arguments)
      receive("send_email", arguments, call_id: call_id)
      approve_if_waiting(@conversation, call_id)
      receive("send_email", arguments, call_id: call_id)
      perform_enqueued_jobs(only: InvocationCallJob)
      receive("send_email", arguments, call_id: call_id)
    end
end
