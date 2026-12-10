require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# #810: a message sent while the agent works, steered or queued, is not lost
# when the person presses Stop. The sidecar takes it in as the next reply,
# which agent/test/advanced.test.mjs checks against the real runtime. Here the
# sidecar is stubbed at Rails' HTTP client, so this checks the page's part:
# each control reaches the sidecar as meant, and the taken-in message is in
# the thread with its answer, before and after a reload.
class StopKeepsWaitingMessageTest < ApplicationSystemTestCase
  include AgentTestHelper

  A = "Plan the whole trip, day by day".freeze
  B = "Make it Lisbon, not Porto".freeze

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the test reads the person it signed in
    @thread = create_conversation(@agent, durable_id: "18")
    @state = { status: "running", failure: nil, pendingInputs: [], queued: [] }
    @entries = [ { id: "1", entryId: 1, role: "user", content: A } ]
    stub_request(:get, "#{SIDECAR}/v1/conversations/18").with(query: hash_including({})).to_return { { body: @state.to_json } }
    stub_request(:get, "#{SIDECAR}/v1/conversations/18/entries").with(query: hash_including({})).to_return do |request|
      after = request.uri.query_values.to_h["after"].to_i
      { body: { entries: @entries.select { it[:entryId] > after }, cursor: @entries.last[:entryId], more: false }.to_json }
    end
    @submitted = stub_request(:post, "#{SIDECAR}/v1/conversations/18/submissions").with(body: hash_including("whenBusy" => "steer"))
      .to_return(status: 202, body: { id: 31, status: "queued" }.to_json)
    @stops = Queue.new
    stub_request(:post, "#{SIDECAR}/v1/conversations/18/cancellations").with { @stops << JSON.parse(it.body) }
      .to_return(body: { cancelled: true }.to_json)
    @thread.sync_quietly
  end

  teardown do
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "a message steered while a reply streams is the next reply after Stop, and stays in the thread after a reload" do
    send_b_while_a_streams
    stop_and_take_b_in
  end

  test "a message queued with Queue instead while a reply streams is the next reply after Stop, and stays in the thread after a reload" do
    send_b_while_a_streams
    queue = stub_request(:patch, "#{SIDECAR}/v1/conversations/18/queued/31").with(body: hash_including("whenBusy" => "followUp"))
      .to_return { @state[:queued] = waiting("followUp"); { body: { changed: true }.to_json } }
    within(".chat__queued") { click_on "Queue instead" }
    assert_selector ".chat__queued", text: "Queued · #{@agent} reads this when it finishes"
    assert_requested queue
    stop_and_take_b_in
  end

  private
    def waiting(mode) = [ { id: "31", mode: mode, text: B, pictures: 0 } ]

    def frame(busy:, tail: "", queued: [])
      @seq = [ @seq.to_i + 1, (Time.current.to_f * 1000).to_i ].max
      @thread.receive_frame(seq: @seq, busy: busy, tail: tail, failure: nil, queued: queued.map(&:stringify_keys))
    end

    # As at 1280 pixels in the report: A's reply streams, B goes in with Enter (a steer) and waits under it.
    def send_b_while_a_streams
      page.current_window.resize_to(1280, 900)
      visit conversation_path(@thread)
      wait_for_live_updates
      wait_for_ready_composer
      frame(busy: true, tail: "Day one: Porto")
      assert_selector ".composer__stop[aria-label=Stop]"

      find("#composer textarea").send_keys(B, :enter)
      wait_until("B to reach the sidecar") { WebMock::RequestRegistry.instance.times_executed(@submitted.request_pattern).positive? }
      @state[:queued] = waiting("steer")
      frame(busy: true, tail: "Day one: Porto, then", queued: waiting("steer"))
      assert_selector ".chat__queued", text: "Steering · #{@agent} reads this after its current step"
      within(".chat__queued") { assert_text B }
    end

    # Stop keeps what waits (preserveQueue), and the sidecar starts it as the next reply:
    # B is taken in, its answer follows, and the thread then has both, reloaded too.
    def stop_and_take_b_in
      find(".composer__stop").click
      assert_equal true, @stops.pop(timeout: Capybara.default_max_wait_time)&.fetch("preserveQueue")
      # Stop redirects here and the page morphs: its streams stay subscribed.
      wait_for_settled_turbo

      @entries += [ { id: "2", entryId: 2, role: "assistant", content: "Day one: Porto, then", stopReason: "aborted" },
                    { id: "3", entryId: 3, role: "user", content: B },
                    { id: "4", entryId: 4, role: "assistant", content: "Lisbon it is." } ]
      @state.merge!(status: "idle", queued: [])
      frame(busy: true, tail: "Lisbon it is.")
      frame(busy: false)

      assert_selector "#messages [data-role=user]:not([data-pending])", text: B
      assert_selector "#messages .ui-bubble", text: "Lisbon it is."
      assert_no_selector ".chat__queued [data-queued]"

      refresh
      assert_selector "#messages [data-role=user]", text: B
      assert_selector "#messages .ui-bubble", text: "Lisbon it is."
    ensure
      page.current_window.resize_to(1400, 1400)
    end
end
