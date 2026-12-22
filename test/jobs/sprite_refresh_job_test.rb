require "test_helper"
require_relative "../test_helpers/agent_test_helper"

class SpriteRefreshJobTest < ActiveSupport::TestCase
  include AgentTestHelper, ActionMailer::TestHelper

  NEWER = "registry.example/acme/assistants-agent:3333333".freeze
  CURRENT = "registry.example/acme/assistants-agent:4444444".freeze

  setup do
    install_sidecar_settings
    @first_user = create_user(name: "Maya", email: "maya@example.com")
    @second_user = create_user(name: "Ben", email: "ben@example.com")
    @first_agent = @first_user.agents.sole
    @second_agent = @second_user.agents.sole
    @first_convo = create_conversation(@first_agent, durable_id: "12").tap { it.update!(last_message_at: 30.minutes.ago, replied_at: 30.minutes.ago) }
    @second_convo = create_conversation(@second_agent, durable_id: "21").tap { it.update!(last_message_at: 30.minutes.ago, replied_at: 30.minutes.ago) }
  end

  teardown { remove_sidecar_settings }

  test "keeps the nightly recurring schedule off until proof passes" do
    schedule = YAML.load_file(Rails.root.join("config/recurring.yml"), aliases: true).dig("production", "sprite_refresh")

    assert_nil schedule
  end

  test "refreshes eligible Sprite computers sequentially and leaves local or off ones alone" do
    first = @first_agent.create_computer!(provider: "sprites", state: "on").tap { it.update_columns(image: NEWER) }
    @second_agent.create_computer!(provider: "local", state: "on")
    @first_convo.record_sprite_image(NEWER)

    stub_request(:get, "#{SIDECAR}/v1/conversations/#{@first_convo.durable_id}/computer")
      .with(query: hash_including(computer: first.name))
      .to_return(body: { waking: nil, state: "stopped", image: NEWER, lastActiveAt: 2.hours.ago.iso8601 }.to_json)
    stub_request(:post, "#{SIDECAR}/v1/conversations/#{@first_convo.durable_id}/computer/rebase")
      .to_return(body: { state: "stopped", image: CURRENT }.to_json)

    with_setting(:pi_durable, :computer_image, CURRENT) do
      SpriteRefreshJob.perform_now
    end

    assert_equal CURRENT, @first_convo.reload.sprite_image
    assert_not_requested :any, %r{/conversations/#{@second_convo.durable_id}/computer}
  end

  test "reports 409 image_not_pulled once across the whole job run with target image and skipped count" do
    first = @first_agent.create_computer!(provider: "sprites", state: "on").tap { it.update_columns(image: NEWER) }
    second = @second_agent.create_computer!(provider: "sprites", state: "on").tap { it.update_columns(image: NEWER) }
    @first_convo.record_sprite_image(NEWER)
    @second_convo.record_sprite_image(NEWER)

    stub_request(:get, "#{SIDECAR}/v1/conversations/#{@first_convo.durable_id}/computer")
      .with(query: hash_including(computer: first.name))
      .to_return(body: { waking: nil, state: "stopped", image: NEWER, lastActiveAt: 2.hours.ago.iso8601 }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/#{@second_convo.durable_id}/computer")
      .with(query: hash_including(computer: second.name))
      .to_return(body: { waking: nil, state: "stopped", image: NEWER, lastActiveAt: 2.hours.ago.iso8601 }.to_json)
    stub_request(:post, "#{SIDECAR}/v1/conversations/#{@first_convo.durable_id}/computer/rebase")
      .to_return(status: 409, body: { error: "image_not_pulled" }.to_json)

    reported = capture_errors do
      assert_no_enqueued_emails do
        with_setting(:alerts, :emails, [ "ops@example.test" ]) do
          with_setting(:pi_durable, :computer_image, CURRENT) do
            SpriteRefreshJob.perform_now
          end
        end
      end
    end

    runtime_reports = reported.select { it[:error].instance_of?(RuntimeError) }
    assert_equal 1, runtime_reports.size
    entry = runtime_reports.sole
    assert entry[:handled]
    assert_includes entry[:error].message, CURRENT
    assert_includes entry[:error].message, "2"
    assert_equal({ image: CURRENT, count: 2 }, entry[:context].except(:rails, :controller, :job))
    assert_requested :post, %r{/computer/rebase\z}, times: 1
    assert_equal NEWER, @first_convo.reload.sprite_image
    assert_equal NEWER, @second_convo.reload.sprite_image
    assert_not first.reload.held?
    assert_not second.reload.held?
  end

  private
    def capture_errors
      reported = []
      subscriber = Struct.new(:events) do
        def report(error, handled:, severity:, context:, source: nil)
          events << { error: error, handled: handled, severity: severity, context: context }
        end
      end.new(reported)
      Rails.error.subscribe(subscriber)
      yield
      reported
    ensure
      Rails.error.unsubscribe(subscriber) if subscriber
    end
end
