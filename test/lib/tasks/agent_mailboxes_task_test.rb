require "test_helper"
require "rake"
require_relative "../../test_helpers/agent_test_helper"

# agents:create_mailboxes makes the mailboxes of agents made before the mail
# host was set up: by default it only says what it would do. A mailbox the
# mail host has already is used only with its login saved here; otherwise the
# agent is skipped, saying why, and no password is changed.
class AgentMailboxesTaskTest < ActiveSupport::TestCase
  include AgentTestHelper

  API = "https://api.mxroute.com"
  DAV = "https://dav.mxroute.com"

  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?("agents:create_mailboxes")
    @robin = create_user(name: "Robin").agents.sole
    @theo = create_user(name: "Theo").agents.sole
    @sam = create_user(name: "Sam").agents.sole
    @calendar = stub_request(:mkcalendar, %r{\A#{Regexp.escape(DAV)}/}).to_return(status: 201)
  end

  test "it says what it would make, and makes nothing unless confirmed" do
    out = run_task(CONFIRM: nil)

    assert_match(/Agent #{@robin.id}: would make a mailbox at agent-#{@robin.id}@agents\.example/, out)
    assert_not_requested :any, /mxroute/
    assert_not @robin.reload.own_mailbox?
  end

  test "confirmed, it makes each one's mailbox, uses one already there with its saved login, and skips one whose password is not here" do
    @theo.update!(caldav_username: "agent-#{@theo.id}@agents.example", caldav_password: "synthetic-saved-password")
    stub_request(:post, "#{API}/domains/agents.example/email-accounts").to_return do |request|
      if JSON.parse(request.body)["username"] == "agent-#{@sam.id}"
        { status: 500, body: { success: false, error: "That email account already exists" }.to_json }
      else
        { status: 200, body: { success: true }.to_json }
      end
    end

    out = run_task(CONFIRM: "yes")

    assert_match(/Agent #{@robin.id}: made agent-#{@robin.id}@agents\.example/, out)
    assert @robin.reload.own_mailbox?
    assert_match(/Agent #{@theo.id}: made agent-#{@theo.id}@agents\.example/, out)
    assert_equal "synthetic-saved-password", @theo.reload.caldav_password
    assert_requested :post, "#{API}/domains/agents.example/email-accounts", times: 2
    assert_match(/Agent #{@sam.id}: skipped: agent-#{@sam.id}@agents\.example already exists on the mail host/, out)
    assert_not @sam.reload.own_mailbox?
    assert_nil @sam.caldav_password

    assert_match(/Agent #{@robin.id}: has a mailbox already/, run_task(CONFIRM: "yes"))
  end

  private
    def run_task(confirm)
      settings = [ [ :mail, :domain, "agents.example" ], [ :mail, :smtp_address, "smtp.agents.example" ], [ :mxroute, :server, "mail.example.net" ],
        [ :mxroute, :username, "example" ], [ :mxroute, :api_key, "synthetic-api-key-1" ] ] # gitleaks:allow
      task = -> { with_env("AGENTS" => [ @robin, @theo, @sam ].map(&:id).join(","), "CONFIRM" => confirm[:CONFIRM]) { capture_io { Rake::Task["agents:create_mailboxes"].execute }.first } }
      settings.reverse.inject(task) { |inner, (service, key, value)| -> { with_setting(service, key, value, &inner) } }.call
    end

    def with_env(values)
      previous = values.keys.index_with { ENV[it] }
      values.each { |key, value| ENV[key] = value }
      yield
    ensure
      previous.each { |key, value| ENV[key] = value }
    end
end
