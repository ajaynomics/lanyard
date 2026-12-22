require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/passbolt_test_helper"

# Recorded stock Radicale 3.8.0.0 responses (test/fixtures/files/radicale/event_only/)
# verifying EventOnly discards REPORT ETags and uses fresh GET validators with If-Match.
class EventOnlyCalendarRadicaleTest < ActiveSupport::TestCase
  include AgentTestHelper, PassboltTestHelper, ActiveJob::TestHelper

  ORIGIN = "https://radicale.example.test"
  COLLECTION = "/fixture/events/"
  ITEM = "#{COLLECTION}tool-event.ics"
  LIST = "events"
  RANGE = { "from" => "2026-11-20T00:00:00Z", "to" => "2026-11-21T00:00:00Z" }.freeze
  STRONG_ETAG = /\A"[\x21\x23-\x7e]+"\z/
  FIXTURES = Rails.root.join("test/fixtures/files/radicale/event_only")

  setup do
    @meta = JSON.parse(FIXTURES.join("meta.json").read)
    @report_tag = @meta.fetch("report_etag")
    @fresh = @meta.fetch("fresh_etag")
    @updated = @meta.fetch("updated_etag")
    @etag = @report_tag
    @body = FIXTURES.join("get_initial.ics").read
    @requests = []

    stub_request(:report, "#{ORIGIN}#{COLLECTION}").to_return do
      @requests << { method: "REPORT", path: COLLECTION, status: 207 }
      { status: 207, headers: { "Content-Type" => "application/xml; charset=utf-8" }, body: FIXTURES.join("report.xml").read }
    end
    stub_request(:get, "#{ORIGIN}#{ITEM}").to_return do
      if @body
        @requests << { method: "GET", path: ITEM, status: 200, etag: @etag }
        { status: 200, headers: { "ETag" => @etag, "Content-Type" => "text/calendar; charset=utf-8" }, body: @body }
      else
        @requests << { method: "GET", path: ITEM, status: @meta.fetch("gone_status") }
        { status: @meta.fetch("gone_status") }
      end
    end
    stub_request(:put, "#{ORIGIN}#{ITEM}").to_return do |request|
      if_match = request.headers["If-Match"]
      if_none_match = request.headers["If-None-Match"]
      if !@body || if_match != @etag || if_none_match
        @requests << { method: "PUT", path: ITEM, status: @meta.fetch("stale_put_status"), if_match:, if_none_match: }
        { status: @meta.fetch("stale_put_status") }
      else
        @etag = @updated
        @body = FIXTURES.join("get_after_save.ics").read
        @put_body = request.body
        status = @meta.fetch("save_put_status")
        @requests << { method: "PUT", path: ITEM, status:, if_match:, if_none_match: }
        { status:, headers: { "ETag" => @etag } }
      end
    end
    stub_request(:delete, "#{ORIGIN}#{ITEM}").to_return do |request|
      if_match = request.headers["If-Match"]
      if_none_match = request.headers["If-None-Match"]
      if !@body || if_match != @etag || if_none_match
        @requests << { method: "DELETE", path: ITEM, status: @meta.fetch("stale_delete_status"), if_match:, if_none_match: }
        { status: @meta.fetch("stale_delete_status") }
      else
        @etag = nil
        @body = nil
        status = @meta.fetch("delete_status")
        @requests << { method: "DELETE", path: ITEM, status:, if_match:, if_none_match: }
        { status: }
      end
    end

    entry = "Synthetic calendar fixture"
    install_fake_passbolt(name: entry, uri: ORIGIN, username: "fixture", password: "synthetic-fixture-value")
    @agent = create_user(name: "CalendarOwner", email: "fixture@example.invalid").agents.sole
    @agent.create_calendar_server!(vault_entry: entry, collection_urls: "#{ORIGIN}#{COLLECTION}")
    @conversation = create_conversation(@agent)
  end

  teardown do
    remove_fake_passbolt
  end

  test "find discards the REPORT version and update and delete use fresh item validators" do
    id, report_version, calendar = @agent.reload.caldav.items(LIST, "events",
      from: Time.iso8601(RANGE.fetch("from")), to: Time.iso8601(RANGE.fetch("to"))).sole
    assert_equal "", report_version, "no validator leaves the REPORT parser"
    assert_equal [ "tool-event", "Original synthetic item" ], [ id, calendar.events.sole.summary.to_s ]

    found = run_call("find", Tool::CalendarFind, RANGE.merge("kind" => "events", "list" => LIST)).fetch(:events).sole
    assert_equal [ LIST, id, "Original synthetic item" ], found.values_at(:list, :id, :title)
    refute found.key?(:etag)
    assert_match STRONG_ETAG, @report_tag

    # A competing CalDAV client edited the item after REPORT; Radicale 3.8 issued a new strong ETag.
    @etag = @fresh
    @body = FIXTURES.join("get_after_competing.ics").read
    assert_match STRONG_ETAG, @fresh
    refute_equal @report_tag, @fresh

    saved = run_call("save", Tool::CalendarSaveEvent, "list" => found[:list], "id" => found[:id], "title" => "Synthetic tool edit").fetch(:saved)
    assert_equal [ id, "Synthetic tool edit", "Competing client's note" ], saved.values_at(:id, :title, :notes)
    sent = Icalendar::Calendar.parse(@put_body).sole.events.sole
    assert_equal [ "tool-event", "Synthetic tool edit", "Competing client's note", "1" ],
      [ sent.uid, sent.summary, sent.description, sent.sequence ].map(&:to_s)
    assert_match STRONG_ETAG, @updated
    assert_equal 3, [ @report_tag, @fresh, @updated ].uniq.size

    assert_equal({ deleted: id, list: LIST }, run_call("delete", Tool::CalendarDelete, "list" => found[:list], "id" => found[:id]))
    assert_nil @body

    assert_equal [ [ "REPORT", COLLECTION, 207 ], [ "REPORT", COLLECTION, 207 ],
      [ "GET", ITEM, 200 ], [ "GET", ITEM, 200 ], [ "PUT", ITEM, 204 ] ],
      @requests.first(5).map { it.values_at(:method, :path, :status) }
    delete_phase = @requests.drop(5)
    assert_equal [ "DELETE", ITEM, 200 ], delete_phase.last.values_at(:method, :path, :status)
    delete_reads = delete_phase[0...-1]
    assert delete_reads.size >= 2 && delete_reads.all? { it.values_at(:method, :path, :status) == [ "GET", ITEM, 200 ] }
    _, _, edit_read, edit_recheck, put = @requests
    delete = delete_phase.last
    assert_equal [ @fresh, @fresh ], [ edit_read, edit_recheck ].map { it.fetch(:etag) }
    assert_equal [ @updated ] * delete_reads.size, delete_reads.map { it.fetch(:etag) }
    assert_equal [ @fresh, @updated ], [ put, delete ].map { it.fetch(:if_match) }
    assert_equal [ nil, nil ], [ put, delete ].map { it.fetch(:if_none_match) }
  end

  private
    def run_call(call_id, tool, arguments)
      name = tool.tool_name
      payload = invocation_payload(@conversation, tool: name, arguments: arguments, call_id: call_id)
      receive = -> { Invocation.receive(@conversation, task_id: payload[:taskId], call_id: call_id, tool: name,
        arguments: arguments, digest: payload[:digest]).deep_symbolize_keys }
      receive.call
      perform_enqueued_jobs(only: InvocationPreviewJob)
      card = @conversation.invocations.find_by!(call_id:)
      if card.awaiting_person?
        card.approve!(by: @agent.user)
        receive.call
      end
      perform_enqueued_jobs(only: InvocationCallJob)
      outcome = receive.call
      result = outcome.fetch(:result) { flunk "#{name} did not return a result: #{outcome.inspect}" }
      refute result.key?(:error), "#{name} refused: #{result[:error]}"
      result
    end
end
