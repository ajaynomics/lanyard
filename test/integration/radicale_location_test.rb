require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/location_alarm_test_helper"

# Location reminders against recorded Radicale 3.8.0.0 responses (docs/calendar.md;
# test/fixtures/files/radicale/location/, captured with test/radicale/sitecustomize.py
# on PYTHONPATH so vobject keeps VALUE=URI longitudes whole). Radicale reorders
# properties and refolds X-APPLE-STRUCTURED-LOCATION across lines mid-word.
class RadicaleLocationTest < ActiveSupport::TestCase
  include AgentTestHelper
  include LocationAlarmTestHelper
  include ActiveJob::TestHelper

  URL = "https://radicale.example.test"
  FIXTURES = Rails.root.join("test/fixtures/files/radicale/location")

  setup do
    @previous_url = Rails.application.config.x.caldav[:url]
    Rails.application.config.x.caldav[:url] = URL
    @agent = create_user(name: "Maya").agents.sole
    @agent.update!(caldav_username: "agent-maya", caldav_password: "any-password")
    @conversation = create_conversation(@agent)
    @meta = JSON.parse(FIXTURES.join("meta.json").read)
    @state = :initial
    @saved_id = nil
    @puts = []

    stub_request(:propfind, "#{URL}/agent-maya/").to_return(
      status: 207, headers: { "Content-Type" => "application/xml; charset=utf-8" },
      body: FIXTURES.join("propfind_home.xml").read
    )
    stub_request(:report, "#{URL}/agent-maya/tasks/").to_return do
      body = case @state
      when :initial then FIXTURES.join("report_initial.xml").read
      else FIXTURES.join("report_with_location.xml").read.gsub("post-letter-1", @saved_id)
      end
      { status: 207, headers: { "Content-Type" => "application/xml; charset=utf-8" }, body: body }
    end
    stub_request(:put, %r{\A#{Regexp.escape(URL)}/agent-maya/tasks/[^/]+\.ics\z}).to_return do |request|
      id = File.basename(URI(request.uri.to_s).path, ".ics")
      @puts << { id: id, headers: request.headers, body: request.body }
      if @state == :initial
        @saved_id = id
        @state = :with_location
        { status: @meta.fetch("put_create_status") }
      else
        next { status: 412 } unless request.headers["If-Match"] == @meta.fetch("with_location_etag")
        @state = :without_location
        { status: @meta.fetch("put_update_status") }
      end
    end
    stub_request(:get, %r{\A#{Regexp.escape(URL)}/agent-maya/tasks/[^/]+\.ics\z}).to_return do |request|
      id = File.basename(URI(request.uri.to_s).path, ".ics")
      next { status: 404 } unless id == @saved_id
      case @state
      when :with_location
        { status: 200, headers: { "ETag" => @meta.fetch("with_location_etag"), "Content-Type" => "text/calendar; charset=utf-8" },
          body: FIXTURES.join("get_with_location.ics").read.gsub("post-letter-1", @saved_id) }
      when :without_location
        { status: 200, headers: { "ETag" => @meta.fetch("without_location_etag"), "Content-Type" => "text/calendar; charset=utf-8" },
          body: FIXTURES.join("get_without_location.ics").read.gsub("post-letter-1", @saved_id) }
      else
        { status: 404 }
      end
    end
  end

  teardown do
    Rails.application.config.x.caldav[:url] = @previous_url
  end

  test "a location alarm comes back from Radicale as it was sent, beside the time alarm, and goes alone" do
    saved = save("c1", "title" => "Post the letter", "due" => "2026-11-20T17:00", "alarm_minutes" => 30, "location" => "Corner Shop")
    sent_with_location = @puts.last.fetch(:body)
    stored = FIXTURES.join("get_with_location.ics").read.gsub("post-letter-1", saved[:id])
    # Radicale refolded X-TITLE across two lines; unfolding restores the exact phone place.
    assert_includes stored, "X-TITLE=Cor\r\n ner Shop:geo:12.345678,-98.765432"
    assert_includes location_alarm(sent_with_location), LocationAlarmTestHelper::PHONE_PLACE
    assert_includes location_alarm(stored), LocationAlarmTestHelper::PHONE_PLACE
    assert_equal location_alarm(sent_with_location).reject { it.start_with?("UID:", "X-WR-ALARMUID:") },
      location_alarm(stored).reject { it.start_with?("UID:", "X-WR-ALARMUID:") }, "the same properties, once unfolded"
    assert_equal time_alarm(sent_with_location), time_alarm(stored)

    found = run_call("c2", "calendar_find", "kind" => "tasks", "query" => "letter")[:result][:tasks].sole
    assert_equal [ "Corner Shop", "arrive" ], found.values_at(:location, :proximity)

    save("c3", "id" => saved[:id], "location" => "")
    sent_cleared = @puts.last.fetch(:body)
    assert_equal @meta.fetch("with_location_etag"), @puts.last.fetch(:headers)["If-Match"]
    assert_nil location_alarm(sent_cleared)
    assert_includes time_alarm(sent_cleared), "TRIGGER;RELATED=END:-PT30M"

    stored_cleared = FIXTURES.join("get_without_location.ics").read.gsub("post-letter-1", saved[:id])
    assert_nil location_alarm(stored_cleared)
    assert_includes time_alarm(stored_cleared), "TRIGGER;RELATED=END:-PT30M"
  end

  test "an unknown place names the saved ones" do
    outcome = run_call("c1", "calendar_save_task", "list" => "tasks", "title" => "Water plants", "location" => "Lighthouse")[:result]
    assert_match "Saved places: Corner Shop.", outcome[:error]
  end

  test "a truncated location from unpatched Radicale without longitude is not learned" do
    truncated = FIXTURES.join("report_initial.xml").read.sub("geo:12.345678,-98.765432", "geo:12.345678")
    stub_request(:report, "#{URL}/agent-maya/tasks/").to_return(
      status: 207, headers: { "Content-Type" => "application/xml; charset=utf-8" }, body: truncated
    )
    outcome = run_call("c1", "calendar_save_task", "list" => "tasks", "title" => "Water plants", "location" => "Corner Shop")[:result]
    assert_match "Saved places: none yet.", outcome[:error]
  end

  private
    def save(call_id, arguments) = run_call(call_id, "calendar_save_task", { "list" => "tasks" }.merge(arguments))[:result].fetch(:saved)

    def run_call(call_id, tool, arguments)
      payload = invocation_payload(@conversation, tool: tool, arguments: arguments, call_id: call_id)
      receive = -> { Invocation.receive(@conversation, task_id: payload[:taskId], call_id: call_id, tool: tool, arguments: arguments, digest: payload[:digest]).deep_symbolize_keys }
      receive.call
      perform_enqueued_jobs(only: InvocationCallJob)
      receive.call
    end
end
