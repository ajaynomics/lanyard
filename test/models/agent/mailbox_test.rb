require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

# Each agent gets a mailbox of her own on the install's mail host,
# agent-<id>@<domain>, for her calendar alone: her mail address stays on the
# catch-all, as before (Agent::Mailbox, AgentMailboxJob).
# The mail host's API is stubbed at the wire; nothing real is called.
class Agent::MailboxTest < ActiveSupport::TestCase
  include AgentTestHelper
  include ActiveJob::TestHelper

  API = "https://api.mxroute.com"
  DAV = "https://dav.mxroute.com"
  MAIL_HOST = [ [ :mxroute, :server, "mail.example.net" ], [ :mxroute, :username, "example" ], [ :mxroute, :api_key, "example-test" ] ].freeze

  setup do
    @maya = create_user(name: "Maya").tap { it.update!(username: "maya") }
    @calls = []
    stub_request(:any, /\A#{Regexp.escape(API)}/).to_return do |request|
      @calls << [ request.method, URI(request.uri.to_s).path, (JSON.parse(request.body) if request.body.present?), request.headers.slice("X-Server", "X-Username", "X-Api-Key") ]
      { status: 200, headers: { "Content-Type" => "application/json" }, body: { success: true }.to_json }
    end
    @calendar = stub_request(:mkcalendar, %r{\A#{Regexp.escape(DAV)}/[^/]+/calendar/\z}).to_return(status: 201)
  end

  test "a new agent gets a mailbox of her own for her calendar, agent-<id>, with no forwarder, once" do
    agent = with_mail_host { perform_enqueued_jobs { @maya.start_agent("Robin") } }.reload
    login = "agent-#{agent.id}@agents.example"
    headers = { "X-Server" => "mail.example.net", "X-Username" => "example", "X-Api-Key" => "example-test" }

    assert_equal [ [ :post, "/domains/agents.example/email-accounts" ] ], @calls.map { it.first(2) }, "one mailbox, no forwarder"
    assert_equal "agent-#{agent.id}", @calls.first.third["username"]
    assert_operator @calls.first.third["password"].length, :>=, 24
    assert_equal headers, @calls.first.fourth

    assert agent.own_mailbox?
    assert_equal [ login, @calls.first.third["password"] ], agent.values_at(:caldav_username, :caldav_password)
    assert_equal "#{DAV}/#{login}/", agent.caldav_home
    assert_requested :mkcalendar, "#{DAV}/#{login}/calendar/", times: 1
    assert_not_equal login, with_mail_host { agent.email_address }, "her mail address stays on the catch-all"

    with_mail_host { perform_enqueued_jobs { AgentMailboxJob.perform_later(agent) } }
    assert_equal 1, @calls.size, "no second mailbox"
    assert_equal @calls.first.third["password"], agent.reload.caldav_password
  end

  test "a calendar the new mailbox already has is kept" do
    stub_request(:mkcalendar, %r{\A#{Regexp.escape(DAV)}/}).to_return(status: 409)
    agent = with_mail_host { perform_enqueued_jobs { @maya.start_agent("Robin") } }.reload

    assert agent.own_mailbox?
    assert_requested :mkcalendar, "#{DAV}/agent-#{agent.id}@agents.example/calendar/", times: 1
  end

  test "without the mail host's settings, a new agent gets nothing made" do
    agent = with_mail_host(only_mail: true) { perform_enqueued_jobs { @maya.start_agent("Robin") } }.reload

    assert_empty @calls
    assert_not_requested @calendar
    assert_not agent.own_mailbox?
    assert_nil agent.caldav_username
  end

  test "a mailbox the mail host refuses is not saved, and says so" do
    agent = @maya.start_agent("Robin")
    stub_request(:post, "#{API}/domains/agents.example/email-accounts").to_return(status: 500, body: { success: false }.to_json)

    error = assert_raises(Agent::Mailbox::Error) { with_mail_host { AgentMailboxJob.perform_now(agent) } }

    assert_match(/make the mailbox/, error.message)
    assert_not agent.reload.own_mailbox?
    assert_nil agent.caldav_username
    assert_not_requested @calendar
  end

  test "a mailbox that exists already, whose password is not here, is left alone: no second one, no new password" do
    agent = @maya.start_agent("Robin")
    stub_request(:post, "#{API}/domains/agents.example/email-accounts")
      .to_return { @calls << [ :post ]; { status: 500, body: { success: false, error: "That email account already exists" }.to_json } }

    error = assert_raises(Agent::Mailbox::Exists) { with_mail_host { Agent::Mailbox.new(agent).create } }

    assert_match(/agent-#{agent.id}@agents\.example already exists/, error.message)
    assert_equal [ [ :post ] ], @calls, "nothing else asked of the mail host"
    assert_not agent.reload.own_mailbox?
    assert_nil agent.caldav_password
    assert_not_requested @calendar
  end

  test "a mailbox that exists already, with its login saved here, is used as it is" do
    agent = @maya.start_agent("Robin")
    agent.update!(caldav_username: "agent-#{agent.id}@agents.example", caldav_password: "synthetic-saved-password")
    stub_request(:mkcalendar, %r{\A#{Regexp.escape(DAV)}/}).to_return(status: 409)

    with_mail_host { Agent::Mailbox.new(agent).create }

    assert_empty @calls, "no mailbox made, no password changed"
    assert agent.reload.own_mailbox?
    assert_equal "synthetic-saved-password", agent.caldav_password
    assert_requested :mkcalendar, "#{DAV}/agent-#{agent.id}@agents.example/calendar/", times: 1
  end

  test "her calendar is her own home on the mail host; another agent's is never asked for nor answered" do
    robin, sam = own_mailbox("Robin"), own_mailbox("Sam")
    robin_home, sam_home = "/#{robin.caldav_username}/", "/#{sam.caldav_username}/"
    stub_request(:propfind, "#{DAV}#{robin_home}").to_return(status: 207, body: multistatus(
      collection(robin_home), collection("#{robin_home}calendar/", "VEVENT"), collection("#{sam_home}calendar/", "VEVENT")))
    stub_request(:report, "#{DAV}#{robin_home}calendar/").to_return(status: 207, body: multistatus(
      item("#{robin_home}calendar/dentist.ics", "Dentist"), item("#{sam_home}calendar/secret.ics", "Sam's secret")))

    caldav = robin.own_caldav
    assert_equal [ "calendar" ], caldav.lists.map { it[:list] }
    assert_equal [ "dentist" ], caldav.items("calendar", "events").map(&:first)

    error = assert_raises(DurableAssistants::Caldav::Error) { caldav.send(:request, Net::HTTP::Get, "#{sam_home}calendar/secret.ics") }
    assert_match(/only its own calendars/, error.message)
    assert_not_requested :any, %r{#{Regexp.escape(sam_home)}}
  end

  test "a 200 response from the mail host with invalid JSON is refused, saves nothing, and reports without leaking the body" do
    agent = @maya.start_agent("Robin")
    stub_request(:post, "#{API}/domains/agents.example/email-accounts").to_return(
      status: 200, headers: { "Content-Type" => "application/json" }, body: "{broken-canary-mxroute")

    report = assert_error_reported(JSON::ParserError) do
      assert_raises(Agent::Mailbox::Error) { with_mail_host { Agent::Mailbox.new(agent).create } }
    end

    assert_not agent.reload.own_mailbox?
    assert_nil agent.mailbox_created_at
    assert_nil agent.caldav_password
    assert_not_requested @calendar
    assert report.handled
    assert_nil report.error.cause
    assert_not_includes report.error.message, "broken-canary-mxroute"
    assert_not_includes report.error.message, "example-test"
  end

  private
    def with_mail_host(only_mail: false, &block)
      settings = [ [ :mail, :domain, "agents.example" ], [ :mail, :smtp_address, "smtp.agents.example" ] ]
      settings += MAIL_HOST unless only_mail
      settings.reverse.inject(block) { |inner, (service, key, value)| -> { with_setting(service, key, value, &inner) } }.call
    end

    def own_mailbox(name)
      with_mail_host do
        @maya.start_agent(name).tap { it.update!(caldav_username: "agent-#{it.id}@agents.example", caldav_password: "synthetic-#{name}", mailbox_created_at: Time.current) }
      end
    end

    def multistatus(*responses)
      %(<?xml version="1.0"?><multistatus xmlns="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">#{responses.join}</multistatus>)
    end

    def collection(href, component = nil)
      %(<response><href>#{href}</href><propstat><prop><resourcetype><collection/>#{"<C:calendar/>" if component}</resourcetype>) +
        (component ? %(<C:supported-calendar-component-set><C:comp name="#{component}"/></C:supported-calendar-component-set>) : "") +
        %(</prop><status>HTTP/1.1 200 OK</status></propstat></response>)
    end

    def item(href, summary)
      ics = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:#{summary.parameterize}\r\nDTSTAMP:20261201T000000Z\r\nDTSTART:20261210T150000Z\r\nSUMMARY:#{summary}\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"
      %(<response><href>#{href}</href><propstat><prop><getetag>"1"</getetag><C:calendar-data>#{ics.encode(xml: :text)}</C:calendar-data></prop><status>HTTP/1.1 200 OK</status></propstat></response>)
    end
end
