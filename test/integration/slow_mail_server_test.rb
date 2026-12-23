require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"
require_relative "../test_helpers/imap_server_test_helper"
require_relative "../test_helpers/passbolt_test_helper"

# A mail server may take minutes to look over a big message before it says yes (a 6.7 MB mail, 22 Dec 2026, was given
# up on after Mail's own 5 seconds). Each of the three ways mail leaves waits long enough for it, and mail whose answer
# never comes is still looked for and never sent again.
class SlowMailServerTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  include AgentTestHelper, EmailTestHelper, ImapServerTestHelper, PassboltTestHelper

  SMTP = "smtp.mail.example.com"
  IMAP = "imap.mail.example.com"
  WAYS = %i[ install own_mailbox own_domain ].freeze
  LIMITS = { open_timeout: 20, read_timeout: 120 }.freeze
  FILES = { 7 => Random.new(7).bytes(7.megabytes), 20 => Random.new(20).bytes(20.megabytes) }.freeze

  # A mail server on the loopback that takes a whole message and then thinks for `thinks` seconds before its final yes
  # (Float::INFINITY: it never says it). Net::SMTP and Mail run for real, over TLS checked as in production, and every
  # byte crosses a real socket; only the thinking is not lived through. While the server thinks, the client's socket
  # compares how long the app would wait with how long the server takes: a wait that is long enough gets the yes at once,
  # a shorter one ends as the real one would, with nothing to read. So no test sleeps and none races a clock.
  class SlowSmtp < HungImapTestHelper::HungImap
    attr_reader :thinks, :taken, :waited

    def initialize(name, thinks:)
      @thinks, @taken, @waited, @thinking, @yes = thinks, [], [], false, Queue.new
      super(name, :serving)
    end

    def thinking? = @thinking

    # Whether the final yes comes to a client that waits `limit` seconds for it.
    def answers_within?(limit)
      waited << limit
      return false if limit && thinks >= limit
      @thinking = false
      @yes << true
    end

    private
      def serve(socket)
        @clients << socket
        Thread.new do
          socket.write "220 slow\r\n"
          talk(socket)
        rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
          nil # the client went first
        ensure
          socket.close
        end
      end

      def talk(client)
        while (line = client.gets("\r\n"))
          case line
          when /\AEHLO/i then client.write "250-slow\r\n250-STARTTLS\r\n250 AUTH PLAIN\r\n"
          when /\ASTARTTLS/i
            client.write "220 go\r\n"
            client = OpenSSL::SSL::SSLSocket.new(client, @context).tap(&:accept)
          when /\AAUTH/i then client.write "235 in\r\n"
          when /\ADATA/i then take(client)
          when /\AQUIT/i then return client.write("221 bye\r\n")
          else client.write "250 ok\r\n"
          end
        end
      end

      def take(client)
        client.write "354 go\r\n"
        message = "".b # read in pieces: SSLSocket#gets looks through all it has again at each one
        message << client.readpartial(1.megabyte) until message.end_with?("\r\n.\r\n")
        taken << message
        @thinking = true
        client.write "250 queued\r\n" if @yes.pop
      end
  end

  # The client's own socket, which asks the server rather than the clock once the message is handed over.
  module Asks
    GIVE_UP = 60 # real seconds with nothing said, which is a broken test
    attr_accessor :server

    def wait_readable(limit = nil)
      give_up = Process.clock_gettime(Process::CLOCK_MONOTONIC) + GIVE_UP
      until super(0.01)
        return if server.thinking? && !server.answers_within?(limit)
        raise "the stand-in mail server said nothing for #{GIVE_UP} s" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > give_up
      end
      self
    end
  end

  setup do
    install_sidecar_settings
    install_email_settings
    Rails.application.config.x.mail.merge!(smtp_address: SMTP, smtp_port: 587, smtp_user_name: "box", smtp_password: "synthetic")
    install_fake_passbolt(name: "Mail", uri: SMTP)
    @way_out = AgentMailer.delivery_method, AgentMailer.smtp_settings
    # Empty, so a mailbox's or a domain's own settings are seen alone and lean on nothing of the install's.
    AgentMailer.delivery_method, AgentMailer.smtp_settings = :smtp, {}
    @alice = create_user(name: "Alice")
    @agent = @alice.agents.sole
  end

  teardown do
    AgentMailer.delivery_method, AgentMailer.smtp_settings = @way_out
    stop_imap
    remove_fake_passbolt
    remove_email_settings
    remove_sidecar_settings
  end

  WAYS.each do |way|
    [ 5, 30, 110 ].product(FILES.keys).each do |thinks, size|
      test "#{way}: a server that takes #{size} MB and thinks for #{thinks} s has it, once, and the send succeeds" do
        with_slow_smtp(SMTP, thinks: thinks) do |server|
          assert_nothing_raised { mail_by(way, FILES[size]).deliver_now }

          assert_operator server.taken.sole.bytesize, :>, size.megabytes
          assert Mail.new(server.taken.sole).attachments.sole.decoded == FILES[size], "the file arrived whole"
          assert_equal [ LIMITS[:read_timeout] ], server.waited
        end
      end
    end

    test "#{way}: a server that never answers is given up on after 120 s, as one that may have taken it" do
      with_slow_smtp(SMTP, thinks: Float::INFINITY) do |server|
        problem = assert_raises(Net::ReadTimeout) { mail_by(way, "short").deliver_now }

        assert_not_kind_of MailServer::NothingSent, problem, "it is never held to be sent again"
        assert_equal [ 1, [ 120 ] ], [ server.taken.size, server.waited ]
      end
    end

    test "#{way}: connecting is given 20 s, and each answer 120 s" do
      assert_equal LIMITS, mail_by(way, "short").delivery_method.settings.slice(*LIMITS.keys)
    end
  end

  test "an agent's mail unanswered for 120 s is being checked, and neither its job run again nor the agent's retry sends it again" do
    start_imap(IMAP, { "Sent" => :Sent })
    @agent.create_mail_account!(address: "desk@mail.example.com", smtp_host: SMTP, imap_host: IMAP, imap_port: @imap.port, vault_entry: "Mail")
    @conversation = create_conversation(@agent)
    mail = { "to" => [ "sam@example.net" ], "subject" => "Closing", "body" => "The papers are attached." }

    with_slow_smtp(SMTP, thinks: Float::INFINITY) do |server|
      outcome = run_call("c1", mail)
      invocation = @conversation.invocations.find_by!(call_id: "c1")
      assert_equal [ 120 ], server.waited
      assert_equal Tool::SendsMailOnce::CHECKING, outcome[:result][:note]
      assert_equal "checking", invocation.dispatch.state
      assert_includes server.taken.sole, invocation.dispatch.provider_id

      # Its worker was stopped as it waited: the job runs again from the start.
      invocation.update_columns(state: "running", result: nil)
      InvocationCallJob.perform_now(invocation)
      assert_equal Tool::SendsMailOnce::CHECKING, invocation.reload.result["note"]
      assert_match(/is still being checked .*so it wasn't sent again/, run_call("c2", mail)[:result][:error])
      assert_equal 1, server.taken.size
    end
  end

  private
    # `name` is this server until the block ends, whatever port it is asked on.
    def with_slow_smtp(name, thinks:)
      server = SlowSmtp.new(name, thinks: thinks)
      open, context = TCPSocket.method(:open), Net::SMTP.method(:default_ssl_context)
      TCPSocket.define_singleton_method(:open) do |host, port, *rest, **options|
        next open.call(host, port, *rest, **options) unless host == name
        open.call("127.0.0.1", server.port).extend(Asks).tap { it.server = server }
      end
      Net::SMTP.define_singleton_method(:default_ssl_context) { |*| context.call(cert_store: server.trust) }
      yield server
    ensure
      TCPSocket.define_singleton_method(:open, open) if open
      Net::SMTP.define_singleton_method(:default_ssl_context, context) if context
      server&.stop
    end

    def mail_by(way, bytes)
      agent = @agent
      case way
      when :install then AgentMailer.smtp_settings = DurableAssistants::Email.smtp_settings
      when :own_mailbox then agent.create_mail_account!(address: "desk@mail.example.com", smtp_host: SMTP, vault_entry: "Mail")
      when :own_domain
        shop = Workspace.make(name: "Shop", owner: @alice)
        agent = @alice.start_agent("Scout", workspace: shop)
        shop.create_mail_domain!(domain: "shop.example.net", smtp_host: SMTP, vault_entry: "Mail")
        agent.reload
      end
      AgentMailer.message_from(agent, to: "sam@example.net", subject: "Closing", body: "Attached.", files: [ [ "closing.bin", bytes ] ])
    end

    def run_call(call_id, arguments)
      receive(arguments, call_id)
      approve_if_waiting(@conversation, call_id)
      receive(arguments, call_id)
      perform_enqueued_jobs(only: InvocationCallJob)
      receive(arguments, call_id)
    end

    def receive(arguments, call_id)
      payload = invocation_payload(@conversation, tool: "send_email", arguments: arguments, call_id: call_id)
      Invocation.receive(@conversation, task_id: payload[:taskId], call_id: call_id, tool: "send_email", arguments: arguments,
        digest: payload[:digest]).deep_symbolize_keys
    end
end
