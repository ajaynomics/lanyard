require "test_helper"
require "net/imap"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"
require_relative "../test_helpers/passbolt_test_helper"

# A workspace's own mail domain has its own catch-all box (#229): each minute
# EmailFetchJob queues one read of it, signed in with the workspace's saved
# sign-in, and its new mail goes to Action Mailbox, which routes it as it does
# the install's (AgentsMailbox). Mail already there when it is first read is
# not news. Net::IMAP and the fake `passbolt` command are the stand-ins.
class WorkspaceMailFetchJobTest < ActiveJob::TestCase
  include AgentTestHelper
  include EmailTestHelper
  include PassboltTestHelper

  # A mailbox as Net::IMAP shows it: messages by UID, each with the time the
  # server took it (INTERNALDATE), its UIDVALIDITY and UIDNEXT.
  class FakeBox
    attr_reader :searches, :logins, :fetched
    attr_accessor :refuse

    def initialize(messages = {}, validity: 7)
      @messages, @validity, @searches, @logins, @fetched = messages, validity, [], [], []
    end

    def login(user, password)
      @logins << [ user, password ]
      raise refuse if refuse
    end

    def examine(_mailbox) = nil
    def disconnect = nil

    def responses(name)
      yield({ "UIDVALIDITY" => [ @validity ], "UIDNEXT" => [ @messages.keys.max.to_i + 1 ] }.fetch(name, []))
    end

    # "n:*" always includes the newest message, even below n, as IMAP does.
    def uid_search(keys)
      @searches << keys
      case keys
      in [ "UID", range ]
        from = range.to_i
        @messages.keys.select { it >= from }.presence || [ @messages.keys.max ].compact
      in [ "SINCE", Date => day ]
        @messages.select { |_, (_, at)| at.to_date >= day }.keys
      end
    end

    def uid_fetch(uids, part)
      @fetched << [ uids, part ]
      uids.flat_map do |uid|
        entries = @messages.fetch(uid)
        if part == "BODY.PEEK[]" && entries.is_a?(Array) && entries.first.is_a?(Hash)
          entries.map { Struct.new(:attr).new(it) }
        else
          raw, at = entries
          Struct.new(:attr).new(part == "INTERNALDATE" ? { "UID" => uid, "INTERNALDATE" => Net::IMAP.encode_time(at).delete('"') } : { "UID" => uid, "BODY[]" => raw })
        end
      end
    end
  end

  SMTP = "mail.field.example.net"
  SHARED = "This catch-all is also an agent's own mailbox, so it is not read: that agent would see every other agent's mail. " \
    "Give the domain a catch-all mailbox no agent owns (docs/email.md).".freeze
  UNCHECKED = "An agent's mailbox on this server has a saved sign-in that can't be read now, so this catch-all can't be told apart from it " \
    "and is not read. Fix that sign-in, or give the domain a catch-all mailbox no agent owns (docs/email.md).".freeze

  setup do
    install_email_settings
    install_fake_passbolt(name: "Field mail", uri: SMTP)
    @original_new = Net::IMAP.method(:new)
    @boxes = { "imap.agents.example" => FakeBox.new, SMTP => FakeBox.new({ 4 => [ raw_mail("old"), 1.day.ago ] }, validity: 3) }
    boxes = @boxes
    Net::IMAP.define_singleton_method(:new) { |host, **| boxes.fetch(host) }
    @field = Workspace.create!(name: "Field")
    @domain = @field.create_mail_domain!(domain: "field.example.net", smtp_host: SMTP, imap_host: SMTP, vault_entry: "Field mail")
  end

  teardown do
    Net::IMAP.define_singleton_method(:new, @original_new)
    remove_fake_passbolt
    remove_email_settings
  end

  test "each minute its box is queued for a read of its own; a domain without one is not" do
    Workspace.create!(name: "Quiet").create_mail_domain!(domain: "quiet.example.net", smtp_host: "mail.quiet.example.net", vault_entry: "Quiet mail")

    assert_enqueued_with(job: WorkspaceMailFetchJob, args: [ @domain ]) { EmailFetchJob.perform_now }
    assert_equal 1, enqueued_jobs.count { it["job_class"] == "WorkspaceMailFetchJob" }
  end

  test "its box is read with its saved sign-in, from the first read on: what was already there is not news" do
    assert_no_difference(-> { ActionMailbox::InboundEmail.count }) { WorkspaceMailFetchJob.perform_now(@domain) }
    assert_equal [ [ "maya", PassboltTestHelper::PASSWORD ] ], @boxes[SMTP].logins
    assert_equal [ 3, 4 ], @domain.reload.values_at(:inbox_validity, :inbox_last_uid)

    @boxes[SMTP] = FakeBox.new({ 4 => [ raw_mail("old"), 1.day.ago ], 5 => [ raw_mail("new"), Time.current ] }, validity: 3)
    assert_difference(-> { ActionMailbox::InboundEmail.count }, 1) { WorkspaceMailFetchJob.perform_now(@domain) }
    assert_equal "<new@example.com>", "<#{ActionMailbox::InboundEmail.last.message_id}>"
    assert_nil @domain.reload.inbox_error
  end

  test "a sign-in saved for another server is not sent to its box; why is kept, in our words" do
    remove_fake_passbolt
    install_fake_passbolt(name: "Field mail", uri: "webmail.elsewhere.example")

    WorkspaceMailFetchJob.perform_now(@domain)
    assert_empty @boxes[SMTP].logins
    assert_equal "Field mail is saved for webmail.elsewhere.example, not #{SMTP}, so it is not sent there.", @domain.reload.inbox_error
  end

  # One mailbox read by two readers, the catch-all and an agent's own inbox,
  # would hand that agent every other agent's mail. The same box is the same
  # incoming server and user name, whatever their case or spaces.
  test "a catch-all that is also an agent's own mailbox is not read; why is kept, and the log names only the workspace" do
    catch_all_signs_in_as "desk@field.example.net"
    desk_account address: "desk@field.example.net"

    log = capture_log { assert_no_difference(-> { ActionMailbox::InboundEmail.count }) { WorkspaceMailFetchJob.perform_now(@domain) } }
    assert_empty @boxes[SMTP].logins
    assert_equal SHARED, @domain.reload.inbox_error
    assert_includes log, "Workspace #{@field.id}'s mail domain: catch-all not read"
    assert_not_includes log, "desk@"
  end

  test "an agent's mailbox whose own saved sign-in is the catch-all's user name is the same box, whatever its address" do
    desk_account address: "frontdesk@field.example.net", vault_entry: "Field mail"

    WorkspaceMailFetchJob.perform_now(@domain)
    assert_empty @boxes[SMTP].logins
    assert_equal SHARED, @domain.reload.inbox_error
  end

  test "case and spaces in the user name or server still make the same box" do
    catch_all_signs_in_as "  Desk@Field.Example.NET "
    desk_account(address: "desk@field.example.net").update_column(:imap_host, SMTP.upcase)

    WorkspaceMailFetchJob.perform_now(@domain)
    assert_empty @boxes[SMTP].logins
    assert_equal SHARED, @domain.reload.inbox_error
  end

  test "an agent of another workspace on the same box is refused too: an address is the install's" do
    catch_all_signs_in_as "desk@field.example.net"
    desk_account address: "desk@field.example.net", agent: create_user(name: "Alice").agents.sole

    WorkspaceMailFetchJob.perform_now(@domain)
    assert_empty @boxes[SMTP].logins
    assert_equal SHARED, @domain.reload.inbox_error
  end

  test "an agent's own mailbox elsewhere, or another user name on the same server, is another box: the catch-all is read" do
    catch_all_signs_in_as "inbox@field.example.net"
    desk_mail_signs_in_as "desk@field.example.net"
    desk_account address: "desk@field.example.net"
    desk_account address: "inbox@other.example.net", imap_host: "imap.other.example.net"

    WorkspaceMailFetchJob.perform_now(@domain)
    assert_equal [ [ "inbox@field.example.net", PassboltTestHelper::PASSWORD ] ], @boxes[SMTP].logins
    assert_nil @domain.reload.inbox_error
  end

  # One agent in the workspace: the provider's catch-all may be its own
  # mailbox, read by its own inbox alone, while the domain only sends.
  # Whether a box is the catch-all is known only from its sign-in. One that
  # can't be read now (missing, emptied, a vault outage) can't say it isn't, so
  # the catch-all waits, rather than hand that agent's mail to whoever it names.
  test "an agent's mailbox on the same server whose saved sign-in can't be read keeps the catch-all unread, and says why without naming it" do
    catch_all_signs_in_as "inbox@field.example.net"
    desk_account address: "desk@field.example.net" # "Desk mail" is in no vault here

    log = capture_log { assert_no_difference(-> { ActionMailbox::InboundEmail.count }) { WorkspaceMailFetchJob.perform_now(@domain) } }
    assert_empty @boxes[SMTP].logins, "the catch-all is not signed in to"
    assert_equal UNCHECKED, @domain.reload.inbox_error
    assert_includes log, "Workspace #{@field.id}'s mail domain: catch-all not read"
    [ "desk@", "Desk mail" ].each { assert_not_includes log, it }
  end

  test "a domain that only sends reads no catch-all, so an agent's own mailbox may be the provider's catch-all" do
    @domain.update!(imap_host: nil)
    account = desk_account(address: "desk@field.example.net", vault_entry: "Field mail")

    EmailFetchJob.perform_now
    assert_enqueued_with(job: MailAccountFetchJob, args: [ account ])
    assert_equal 0, enqueued_jobs.count { it["job_class"] == "WorkspaceMailFetchJob" }
    assert_nil @domain.fetch_catch_all
    assert_empty @boxes[SMTP].logins
    assert_nil @domain.reload.inbox_error
    assert_equal "scout@field.example.net", field_agent.reload.email_address
    assert_equal SMTP, @domain.delivery_options[:address]
  end

  test "a flags-only IMAP answer twice skips, reports Workspace::MailDomain::EmptyMessage with ids, advances inbox_last_uid, and reads later mail" do
    @domain.update!(inbox_validity: 3, inbox_last_uid: 4, inbox_read_at: 1.hour.ago)
    @boxes[SMTP] = FakeBox.new({
      5 => [ { "UID" => 5, "FLAGS" => [ :Seen ] } ],
      6 => [ Mail.new(from: "a@mail.example.test", to: "scout@field.example.net", subject: "after-nil", body: "after-nil", message_id: "<after-nil@mail.example.test>").to_s, 1.minute.ago ]
    }, validity: 3)

    report = nil
    log = capture_log do
      report = assert_error_reported(Workspace::MailDomain::EmptyMessage) do
        assert_difference(-> { ActionMailbox::InboundEmail.count }, 1) { WorkspaceMailFetchJob.perform_now(@domain) }
      end
    end

    assert_equal 6, @domain.reload.inbox_last_uid
    assert_equal "after-nil@mail.example.test", ActionMailbox::InboundEmail.order(:id).last.message_id
    assert_match(/Workspace::MailDomain::EmptyMessage/, log)
    assert_match(/UID 5/, log)
    assert_equal({ mail_domain_id: @domain.id, workspace_id: @field.id, uid: 5 }, report.context.except(:rails, :job))
  end

  test "a transient catch-all outage rides out within PollingOutage::FOR and reports once when sustained" do
    cache, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new
    @boxes[SMTP].refuse = Timeout::Error.new("imap down #{PassboltTestHelper::PASSWORD} #{@domain.domain}")

    freeze_time do
      log = capture_log { assert_no_error_reported { WorkspaceMailFetchJob.perform_now(@domain) } }
      warn_lines = log.lines.grep(/polling_outage|catch-all not read/).join
      assert_match "polling_outage/workspace_mail_domain/#{@domain.id}", warn_lines
      assert_not_includes log, PassboltTestHelper::PASSWORD
      assert_not_includes log, "Field mail"
      assert_not_includes warn_lines, "field.example.net"

      travel(PollingOutage::FOR - 1.second)
      assert_no_error_reported { WorkspaceMailFetchJob.perform_now(@domain.reload) }

      travel(1.second)
      assert_error_reported(Timeout::Error) { WorkspaceMailFetchJob.perform_now(@domain.reload) }
      assert_no_error_reported { WorkspaceMailFetchJob.perform_now(@domain.reload) }
    end
  ensure
    Rails.cache = cache if cache
  end

  test "a server BYE rides out within PollingOutage::FOR and reports once when sustained" do
    cache, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new
    bye = Net::IMAP::TaggedResponse.new(nil, "BYE", Net::IMAP::ResponseText.new(nil, "Server shutting down"), "* BYE Server shutting down\r\n")
    @boxes[SMTP].refuse = Net::IMAP::ByeResponseError.new(bye)

    freeze_time do
      log = capture_log { assert_no_error_reported { WorkspaceMailFetchJob.perform_now(@domain) } }
      assert_match "polling_outage/workspace_mail_domain/#{@domain.id}", log

      travel(PollingOutage::FOR)
      assert_error_reported(Net::IMAP::ByeResponseError) { WorkspaceMailFetchJob.perform_now(@domain.reload) }
      assert_no_error_reported { WorkspaceMailFetchJob.perform_now(@domain.reload) }
    end
  ensure
    Rails.cache = cache if cache
  end

  test "a refused sign-in or IMAP refusal past PollingOutage::FOR sets inbox_error and does not fail the job" do
    cache, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new
    @boxes[SMTP].refuse = Net::IMAP::NoResponseError.new(Net::IMAP::TaggedResponse.new("A1", "NO", Net::IMAP::ResponseText.new(nil, "AUTHENTICATIONFAILED #{PassboltTestHelper::PASSWORD}"), ""))

    freeze_time do
      assert_nothing_raised { WorkspaceMailFetchJob.perform_now(@domain) }
      assert_includes @domain.reload.inbox_error, "refused"

      travel(PollingOutage::FOR + 1.minute)
      assert_nothing_raised { WorkspaceMailFetchJob.perform_now(@domain.reload) }
      assert_includes @domain.reload.inbox_error, "refused"

      @boxes[SMTP].refuse = Workspace::MailDomain::SignInError.new("sign-in missing #{PassboltTestHelper::PASSWORD}")
      travel(PollingOutage::FOR + 1.minute)
      assert_nothing_raised { WorkspaceMailFetchJob.perform_now(@domain.reload) }
      assert_includes @domain.reload.inbox_error, "sign-in missing"
    end
  ensure
    Rails.cache = cache if cache
  end

  test "a shared catch-all reports to Rails.error with IDs only and never leaks address or password" do
    catch_all_signs_in_as "desk@field.example.net"
    desk_account address: "desk@field.example.net"

    report = assert_error_reported(RuntimeError) do
      WorkspaceMailFetchJob.perform_now(@domain)
    end

    assert report.handled
    assert_equal :warning, report.severity
    assert_includes report.error.message, "Workspace::MailDomain::SharedMailbox"
    assert_equal({ workspace_id: @field.id, mail_domain_id: @domain.id }, report.context.except(:rails, :job))
    haystack = "#{report.error.message}\n#{report.context.except(:rails, :job).inspect}"
    [ "desk@field.example.net", "field.example.net", PassboltTestHelper::PASSWORD, "Field mail" ].each do |secret|
      assert_not_includes haystack, secret
    end
  end

  private
    def catch_all_signs_in_as(user_name)
      remove_fake_passbolt
      install_fake_passbolt(name: "Field mail", uri: SMTP, username: user_name)
    end

    # A second entry, "Desk mail", for the same server, signing in as user_name,
    # beside the catch-all's: read in process, where a test answers each read.
    def desk_mail_signs_in_as(user_name)
      Rails.application.config.x.passbolt[:url] = "https://passwords.example"
      field = @passbolt_answers["list"].sole
      install_fake_native_vault do |operation, id, answers|
        case operation
        when "list" then [ field, { "id" => "d35k", "name" => "Desk mail", "uri" => SMTP } ]
        when "read" then id == "d35k" ? answers["read"].merge("name" => "Desk mail", "username" => user_name) : answers["read"]
        end
      end
    end

    # "Desk mail" is in no vault here, so only the address can match, unless a test names the catch-all's entry.
    def desk_account(address:, vault_entry: "Desk mail", imap_host: SMTP, agent: field_agent, **sending)
      sending = { smtp_host: SMTP } if sending.empty? && agent.mail_accounts.none?
      agent.mail_accounts.create!(address:, imap_host:, vault_entry:, read_only: sending.empty?, **sending)
    end

    def field_agent = @field_agent ||= create_user(name: "Olive").start_agent("Scout", workspace: @field)

    def capture_log
      io = StringIO.new
      logger = ActiveSupport::Logger.new(io)
      Rails.logger.broadcast_to(logger)
      yield
      io.string
    ensure
      Rails.logger.stop_broadcasting_to(logger)
    end

    def raw_mail(id) = Mail.new(from: "a@example.com", to: "scout@field.example.net", subject: id, body: id, message_id: "<#{id}@example.com>").to_s
end
