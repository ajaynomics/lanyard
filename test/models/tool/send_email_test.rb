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

  test "an SMTP 550 recipient refusal reports plainly that nothing was sent without echoing server text or Bcc" do
    arguments = { "to" => [ "alice@example.com" ], "subject" => "Trip", "body" => "Booked." }
    commands = with_smtp_refusal("550 5.1.1 <secret-bcc@example.test>: private server detail") do
      outcome = run_call("c550", arguments)
      invocation = @conversation.invocations.find_by!(call_id: "c550")

      assert outcome[:isError]
      assert_equal "failed", invocation.state
      assert_equal "not_sent", invocation.dispatch.state
      expected = "The mail server refused the address (SMTP 550), so nothing was sent. Check the address and tell your person it was not sent."
      assert_equal expected, invocation.error
      assert_equal "Approved, but it failed: #{expected}", outcome.dig(:result, :error)
      assert_no_match(/may or may not have happened|secret-bcc@example\.test|private server detail/i, outcome.dig(:result, :error))
      assert_equal outcome, run_call("c550", arguments)
    end

    assert_equal 1, commands.count { it.start_with?("RCPT TO:") }, "refused address is not tried again"
    assert_empty commands.select { it.start_with?("DATA") }, "no message body went over SMTP after RCPT TO 550"
  end

  test "an SMTP 554 message refusal after DATA reports plainly that nothing was sent" do
    arguments = { "to" => [ "alice@example.com" ], "subject" => "Trip", "body" => "Booked." }
    commands = with_smtp_refusal("554 5.7.1 Message rejected by policy", on: :data) do
      outcome = run_call("c554", arguments)
      invocation = @conversation.invocations.find_by!(call_id: "c554")

      assert outcome[:isError]
      assert_equal "failed", invocation.state
      assert_equal "not_sent", invocation.dispatch.state
      expected = "The mail server refused the message (SMTP 554), so nothing was sent. Tell your person it was not sent."
      assert_equal expected, invocation.error
      assert_equal "Approved, but it failed: #{expected}", outcome.dig(:result, :error)
      assert_no_match(/may or may not have happened|Message rejected by policy/i, outcome.dig(:result, :error))
    end

    assert_equal 1, commands.count { it.start_with?("DATA") }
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

  test "a body whose first line is a shell error is refused before sending and delivers no mail" do
    shell_errors = [
      "cat: can't open '/home/agent/work/drafts/body.md': No such file or directory",
      "sh: 1: cannot open /home/agent/work/body.md: No such file",
      "/bin/sh: 1: compose: command not found",
      "cat: /home/agent/work/missing.txt: No such file or directory",
      "\n  cat: can't open '/home/agent/work/body.md'"
    ]

    shell_errors.each_with_index do |body, index|
      outcome = run_call("shell-#{index}", "to" => [ "alice@example.com" ], "subject" => "Update", "body" => body)
      assert_equal true, outcome[:isError], body
      assert_match(/shell error/i, outcome.dig(:result, :error))
    end

    # Refused before creating an approval card for an outside recipient too.
    outside = receive("send_email", { "to" => [ "pat@example.test" ], "subject" => "Update",
      "body" => shell_errors.first }, call_id: "shell-outside")
    assert_equal "done", outside[:status]
    assert_equal true, outside[:isError]

    # Defense-in-depth: direct call past refusal still refuses without sending.
    direct = @conversation.invocations.create!(task_id: "t-direct", call_id: "shell-direct", tool_name: "send_email",
      arguments: { "to" => [ "alice@example.com" ], "subject" => "Update", "body" => shell_errors.first },
      digest: "d-direct", state: "running")
    assert_raises(Tool::Refusal) { Tool::SendEmail.new(direct).call(to: [ "alice@example.com" ], subject: "Update", body: shell_errors.first) }
    assert_empty ActionMailer::Base.deliveries

    # Ordinary emails mentioning those words on line 1 or later still send.
    ordinary = [
      "I can't open the PDF you sent, could you resend it?",
      "Re the server: No such file or directory errors went away after the move.",
      "Re: I can't open the PDF you sent.",
      "Hi Alice,\n\ncat: can't open '/home/agent/work/body.md': No such file or directory"
    ]
    ordinary.each_with_index do |body, index|
      outcome = run_call("ordinary-#{index}", "to" => [ "alice@example.com" ], "subject" => "Note #{index}", "body" => body)
      assert_equal false, outcome[:isError], body
    end
    assert_equal ordinary.size, ActionMailer::Base.deliveries.size
  end

  test "a blank or whitespace-only body is refused before sending and delivers no mail" do
    outcome = run_call("blank-body", "to" => [ "alice@example.com" ], "subject" => "Update", "body" => "   \n\t  ")
    assert_equal true, outcome[:isError]
    assert_match(/blank/i, outcome.dig(:result, :error))
    assert_empty ActionMailer::Base.deliveries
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

    # A real loopback SMTP server speaking enough RFC 5321 for Net::SMTP to hit
    # a 5xx refusal at RCPT TO (:rcpt) or after DATA (:data), returning the
    # commands received so the test can check nothing was retried or sent.
    def with_smtp_refusal(reply, on: :rcpt)
      commands = []
      listener = TCPServer.new("127.0.0.1", 0)
      listener.listen(Socket::SOMAXCONN)
      ready = Queue.new
      server = Thread.new do
        ready << true
        loop do
          socket = listener.accept
          begin
            socket.write("220 smtp.example.test ESMTP\r\n")
            while (line = socket.gets)
              command = line.strip
              commands << command
              case command
              when /\AEHLO/i then socket.write("250-smtp.example.test\r\n250 OK\r\n")
              when /\AMAIL FROM:/i then socket.write("250 OK\r\n")
              when /\ARCPT TO:/i then socket.write(on == :rcpt ? "#{reply}\r\n" : "250 OK\r\n")
              when /\ADATA\z/i
                socket.write("354 End data with <CR><LF>.<CR><LF>\r\n")
                while (data_line = socket.gets) && data_line != ".\r\n"
                end
                socket.write("#{reply}\r\n")
              when /\ARSET\z/i then socket.write("250 OK\r\n")
              when /\AQUIT\z/i then socket.write("221 Bye\r\n"); break
              else socket.write("500 Unknown\r\n")
              end
            end
          rescue IOError, SystemCallError
            nil
          ensure
            socket.close unless socket.closed?
          end
        end
      rescue IOError
        nil
      end
      ready.pop
      previous_method, previous_settings = AgentMailer.delivery_method, AgentMailer.smtp_settings
      AgentMailer.delivery_method = :smtp
      AgentMailer.smtp_settings = { address: "127.0.0.1", port: listener.addr[1], enable_starttls_auto: false }
      yield
      commands
    ensure
      AgentMailer.delivery_method = previous_method if previous_method
      AgentMailer.smtp_settings = previous_settings if previous_settings
      listener&.close
      if server && !server.join(2)
        server.kill
        raise "fake SMTP server thread did not stop after 2s" unless $!
      end
    end
end
