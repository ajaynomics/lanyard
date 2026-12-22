require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

class Computer::SpriteRefreshTest < ActiveSupport::TestCase
  include AgentTestHelper, ActionMailer::TestHelper

  LEGACY = "registry.example/acme/assistants-agent:1111111".freeze
  NEWER = "registry.example/acme/assistants-agent:3333333".freeze
  CURRENT = "registry.example/acme/assistants-agent:4444444".freeze

  setup do
    install_sidecar_settings
    @user = create_user(name: "Maya", email: "member@example.com")
    @agent = @user.agents.sole
    @conversation = create_conversation(@agent)
    @conversation.update!(last_message_at: 30.minutes.ago, replied_at: 30.minutes.ago)
    @computer = @agent.create_computer!(provider: "sprites", state: "on")
    @computer.update_columns(image: NEWER)
    @conversation.record_sprite_image(NEWER)
    @events = []
  end

  teardown { remove_sidecar_settings }

  test "skips local or turned-off computers without contacting the sidecar" do
    @computer.update_columns(provider: "local")
    with_current_image do
      result = @computer.refresh_image
      assert_equal :skipped, result[:status]
      assert_equal :not_sprite, result[:reason]
    end

    @computer.update_columns(provider: "sprites", state: "off")
    with_current_image do
      result = @computer.refresh_image
      assert_equal :skipped, result[:status]
      assert_equal :not_sprite, result[:reason]
    end
    assert_not_requested :any, %r{\A#{Regexp.escape(SIDECAR)}/v1/conversations/}
  end

  test "skips when the install configures no current computer image" do
    with_setting(:pi_durable, :computer_image, nil) do
      result = @computer.refresh_image
      assert_equal :skipped, result[:status]
      assert_equal :no_current_image, result[:reason]
    end
    assert_not_requested :any, %r{\A#{Regexp.escape(SIDECAR)}/v1/conversations/}
  end

  test "skips with :unknown_image when platform and recorded sprite images are blank" do
    @conversation.update!(sprite_image: nil)
    stub_sprite_state(state: "stopped", image: nil, last_active_at: 2.hours.ago.iso8601)

    with_current_image do
      result = @computer.refresh_image
      assert_equal({ status: :skipped, reason: :unknown_image }, result.dig(:sprites, @conversation.id))
    end
    assert_not_requested :post, %r{/computer/rebase\z}
  end

  test "a computer on a named service is looked up and rebased there" do
    @computer.update!(sprite_service: "example")
    @conversation.record_sprite_image(LEGACY)
    looked = stub_request(:get, "#{SIDECAR}/v1/conversations/#{@conversation.durable_id}/computer")
      .with(query: hash_including(computer: @computer.name, service: "example"))
      .to_return(status: 200, body: { state: "stopped", image: LEGACY, lastActiveAt: 2.hours.ago.iso8601 }.to_json)
    rebased = stub_request(:post, "#{SIDECAR}/v1/conversations/#{@conversation.durable_id}/computer/rebase")
      .with(body: hash_including(computer: @computer.name, service: "example"))
      .to_return(status: 200, body: { state: "stopped", image: CURRENT }.to_json)

    with_current_image { assert_equal :rebased, @computer.refresh_image.dig(:sprites, @conversation.id, :status) }

    assert_requested looked
    assert_requested rebased
  end

  test "rebases any known image including formerly legacy images with no floor setting" do
    @conversation.record_sprite_image(LEGACY)
    stub_sprite_state(state: "stopped", image: LEGACY, last_active_at: 2.hours.ago.iso8601)
    stub_sprite_action(:rebase, body: { state: "stopped", image: CURRENT })

    with_current_image do
      result = @computer.refresh_image
      assert_equal :rebased, result.dig(:sprites, @conversation.id, :status)
    end

    assert_requested :post, "#{SIDECAR}/v1/conversations/#{@conversation.durable_id}/computer/rebase", times: 1
    assert_equal CURRENT, @conversation.reload.sprite_image
  end

  test "skips when the Sprite is already on the current image" do
    @conversation.record_sprite_image(CURRENT)
    stub_sprite_state(state: "stopped", image: CURRENT)

    with_current_image do
      result = @computer.refresh_image
      assert_equal :already_current, result.dig(:sprites, @conversation.id, :reason)
    end
    assert_not_requested :post, %r{/computer/rebase\z}
  end

  test "skips as already_current when platform and pinned images share a sha256 digest, and rebases when digests differ" do
    digest = "a" * 64
    other_digest = "b" * 64
    pinned = "registry.example/acme/assistants-agent:4444444@sha256:#{digest}"
    same_digest_ref = "registry.example/acme/assistants-agent@sha256:#{digest.upcase}"
    different_digest_ref = "registry.example/acme/assistants-agent:3333333@sha256:#{other_digest}"

    @conversation.record_sprite_image(NEWER)
    stub_sprite_state(state: "stopped", image: same_digest_ref, last_active_at: 2.hours.ago.iso8601)

    with_setting(:pi_durable, :computer_image, pinned) do
      result = @computer.refresh_image
      assert_equal({ status: :skipped, reason: :already_current }, result.dig(:sprites, @conversation.id))
    end
    assert_not_requested :post, %r{/computer/rebase\z}
    assert_equal same_digest_ref, @conversation.reload.sprite_image

    stub_sprite_state(state: "stopped", image: different_digest_ref, last_active_at: 2.hours.ago.iso8601)
    stub_sprite_action(:rebase, body: { state: "stopped", image: pinned })

    with_setting(:pi_durable, :computer_image, pinned) do
      result = @computer.refresh_image
      assert_equal :rebased, result.dig(:sprites, @conversation.id, :status)
    end
    assert_requested :post, "#{SIDECAR}/v1/conversations/#{@conversation.durable_id}/computer/rebase", times: 1
    assert_equal pinned, @conversation.reload.sprite_image
  end

  test "skips when keep_image is set" do
    @computer.update!(keep_image: true)
    with_current_image do
      result = @computer.refresh_image
      assert_equal :skipped, result[:status]
      assert_equal :kept, result[:reason]
    end
    assert_not_requested :any, %r{\A#{Regexp.escape(SIDECAR)}/v1/conversations/}
  end

  test "skips when a turn is in flight via live_reply?, active invocation, or unaccepted submission" do
    @conversation.update!(execution_status: "running")
    with_current_image do
      assert_equal :turn_in_flight, @computer.refresh_image.dig(:sprites, @conversation.id, :reason)
    end

    @conversation.update!(execution_status: "idle")
    invocation = @conversation.invocations.create!(task_id: "1", call_id: "c1", tool_name: "bash", digest: "d1", state: :running)
    with_current_image do
      assert_equal :turn_in_flight, @computer.refresh_image.dig(:sprites, @conversation.id, :reason)
    end
    invocation.update!(state: :succeeded)

    @conversation.submissions.create!(
      request_id: "req-1", input_digest: "in", payload_digest: "pay", definition_digest: "def",
      durable_id: @conversation.durable_id, accepted_at: nil
    )
    with_current_image do
      assert_equal :turn_in_flight, @computer.refresh_image.dig(:sprites, @conversation.id, :reason)
    end
    assert_not_requested :any, %r{\A#{Regexp.escape(SIDECAR)}/v1/conversations/}
  end

  test "skips when an inbound or outbound call is live" do
    call = @agent.voice_calls.create!(delivery_id: "d1", body_digest: "b1", session_id: "s1", outcome: "accepted")
    call.create_post_call_report!(workspace_id: @agent.workspace_id, actor_id: @user.id, matched_at_answer: true)
    with_current_image do
      assert_equal :live_call, @computer.refresh_image.dig(:sprites, @conversation.id, :reason)
    end
    call.post_call_report.update!(captured_at: Time.current)

    inv = @conversation.invocations.create!(task_id: "2", call_id: "c2", tool_name: "place_call", digest: "d2", state: :succeeded)
    inv.create_outbound_call!(purpose: "Check status")
    with_current_image do
      assert_equal :live_call, @computer.refresh_image.dig(:sprites, @conversation.id, :reason)
    end
    assert_not_requested :any, %r{\A#{Regexp.escape(SIDECAR)}/v1/conversations/}
  end

  test "skips when held or last active under 10 minutes ago" do
    @computer.hold!
    with_current_image do
      result = @computer.refresh_image
      assert_equal :held, result[:reason]
    end
    @computer.release!

    @conversation.update!(last_message_at: 5.minutes.ago)
    with_current_image do
      assert_equal :recently_active, @computer.refresh_image.dig(:sprites, @conversation.id, :reason)
    end

    @conversation.update!(last_message_at: 30.minutes.ago)
    stub_sprite_state(state: "running", image: NEWER, last_active_at: 3.minutes.ago.iso8601)
    with_current_image do
      assert_equal :recently_active, @computer.refresh_image.dig(:sprites, @conversation.id, :reason)
    end

    stub_sprite_state(state: "stopped", image: NEWER, last_active_at: "not-a-timestamp")
    with_current_image do
      assert_equal :recently_active, @computer.refresh_image.dig(:sprites, @conversation.id, :reason)
    end
    assert_not_requested :post, %r{/computer/rebase\z}
  end

  test "skips when conversation.status is running without contacting the sidecar" do
    @conversation.update_columns(execution_status: "idle", status: "running")

    with_current_image do
      assert_equal({ status: :skipped, reason: :turn_in_flight }, @computer.refresh_image.dig(:sprites, @conversation.id))
    end
    assert_not_requested :any, %r{\A#{Regexp.escape(SIDECAR)}/v1/conversations/}
  end

  test "skips when sidecar reports the Sprite missing or unavailable" do
    stub_sprite_state(state: "missing", image: nil)
    with_current_image do
      assert_equal({ status: :skipped, reason: :missing }, @computer.refresh_image.dig(:sprites, @conversation.id))
    end

    stub_sprite_state(state: "cold", image: NEWER, last_active_at: 2.hours.ago.iso8601)
    with_current_image do
      assert_equal({ status: :skipped, reason: :unavailable }, @computer.refresh_image.dig(:sprites, @conversation.id))
    end
    assert_not_requested :post, %r{/computer/rebase\z}
  end

  test "re-checks live_call and turn_in_flight inside the hold and releases hold without rebasing" do
    outbound_call = nil
    stub_sprite_state(state: "running", image: NEWER, last_active_at: 2.hours.ago.iso8601) do
      inv = @conversation.invocations.create!(task_id: "late-call", call_id: "c-late", tool_name: "place_call", digest: "d-late", state: :succeeded)
      outbound_call = inv.create_outbound_call!(purpose: "Started after precheck")
    end
    with_current_image do
      assert_equal({ status: :skipped, reason: :live_call }, @computer.refresh_image.dig(:sprites, @conversation.id))
    end
    assert_not @computer.reload.held?

    outbound_call.update!(ended_at: Time.current)
    stub_sprite_state(state: "running", image: NEWER, last_active_at: 2.hours.ago.iso8601) do
      @conversation.update!(execution_status: "running")
    end
    with_current_image do
      assert_equal({ status: :skipped, reason: :turn_in_flight }, @computer.refresh_image.dig(:sprites, @conversation.id))
    end
    assert_not @computer.reload.held?
    assert_not_requested :post, %r{/computer/rebase\z}
  end

  test "leaves an operator hold taken before the lock intact without rebasing" do
    stub_sprite_state(state: "stopped", image: NEWER, last_active_at: 2.hours.ago.iso8601) do
      Computer.find(@computer.id).hold!
    end

    with_current_image do
      assert_equal({ status: :skipped, reason: :held }, @computer.refresh_image.dig(:sprites, @conversation.id))
    end
    assert @computer.reload.held?, "operator hold stays in place"
    assert_not_requested :post, %r{/computer/rebase\z}
  end

  test "rebases a Sprite onto the current image" do
    @conversation.record_sprite_image(NEWER)
    stub_sprite_state(state: "stopped", image: NEWER, last_active_at: 2.hours.ago.iso8601)
    stub_sprite_action(:rebase, body: { state: "stopped", image: CURRENT })

    with_current_image do
      result = @computer.refresh_image
      assert_equal :rebased, result.dig(:sprites, @conversation.id, :status)
    end

    assert_equal CURRENT, @conversation.reload.sprite_image
    assert_not_requested :delete, %r{/computer}
  end

  test "stopped Sprite holds, calls rebase once, releases, updates sprite_image, and never remakes or deletes" do
    stub_sprite_state(state: "stopped", image: NEWER, last_active_at: 2.hours.ago.iso8601)
    stub_sprite_action(:rebase, body: { name: "#{@computer.name}-c#{@conversation.durable_id}", state: "stopped", image: CURRENT }) do
      assert @computer.reload.held?, "held during rebase"
      assert_equal NEWER, @conversation.reload.sprite_image, "sprite_image updates only after rebase and release"
    end

    with_current_image do
      result = @computer.refresh_image
      assert_equal :rebased, result.dig(:sprites, @conversation.id, :status)
    end

    assert_equal [ "rebase" ], @events
    assert_not @computer.reload.held?, "released after rebase"
    assert_equal CURRENT, @conversation.reload.sprite_image
    assert_not_requested :delete, %r{/computer}
  end

  test "running Sprite follows hold!, rebase_computer, release!, then updates sprite_image and never recreates" do
    stub_sprite_state(state: "running", image: NEWER, last_active_at: 2.hours.ago.iso8601)
    stub_sprite_action(:rebase, body: { state: "running", image: CURRENT }) do
      assert @computer.reload.held?, "held during rebase"
      assert_equal NEWER, @conversation.reload.sprite_image, "sprite_image updates after release!"
    end

    with_current_image do
      result = @computer.refresh_image
      assert_equal :rebased, result.dig(:sprites, @conversation.id, :status)
    end

    assert_equal [ "rebase" ], @events
    assert_not @computer.reload.held?, "released after rebase"
    assert_equal CURRENT, @conversation.reload.sprite_image
    assert_not_requested :delete, %r{/computer}
  end

  test "transient 502 rebase failure retries once inside the hold and succeeds without alerting" do
    stub_sprite_state(state: "running", image: NEWER, last_active_at: 2.hours.ago.iso8601)
    stub_request(:post, "#{SIDECAR}/v1/conversations/#{@conversation.durable_id}/computer/rebase")
      .to_return(
        { status: 502, body: { error: "rebase_failed" }.to_json },
        { status: 200, body: { state: "stopped", image: CURRENT }.to_json }
      )

    assert_no_error_reported do
      assert_no_enqueued_emails do
        with_setting(:alerts, :emails, [ "ops@example.test" ]) do
          with_current_image do
            result = @computer.refresh_image
            assert_equal :rebased, result.dig(:sprites, @conversation.id, :status)
          end
        end
      end
    end

    assert_requested :post, "#{SIDECAR}/v1/conversations/#{@conversation.durable_id}/computer/rebase", times: 2
    assert_equal CURRENT, @conversation.reload.sprite_image
    assert_not @computer.reload.held?
  end

  test "persistent 500 rebase failure retries once, reports, alerts operators, leaves sprite_image unchanged, and releases hold" do
    stub_sprite_state(state: "running", image: NEWER, last_active_at: 2.hours.ago.iso8601)
    stub_request(:post, "#{SIDECAR}/v1/conversations/#{@conversation.durable_id}/computer/rebase")
      .to_return do
        assert @computer.reload.held?, "held before rebase request"
        { status: 500, body: { error: "rebase_failed" }.to_json }
      end

    report = assert_error_reported(DurableAssistants::PiDurable::Client::Error) do
      assert_enqueued_email_with AlertMailer, :sprite_rebase_failed, args: [ @computer, @conversation, { to: "ops@example.test" } ] do
        with_setting(:alerts, :emails, [ "ops@example.test" ]) do
          with_current_image do
            result = @computer.refresh_image
            assert_equal :failed, result.dig(:sprites, @conversation.id, :status)
          end
        end
      end
    end

    assert report.handled
    assert_equal :error, report.severity
    assert_equal @computer.id, report.context[:computer_id]
    assert_equal @conversation.id, report.context[:conversation_id]
    assert_requested :post, "#{SIDECAR}/v1/conversations/#{@conversation.durable_id}/computer/rebase", times: 2
    assert_equal NEWER, @conversation.reload.sprite_image
    assert_not @computer.reload.held?
    assert_not_requested :delete, %r{/computer}
  end

  test "409 rebase refusal does not retry and sends no operator email" do
    stub_sprite_state(state: "running", image: NEWER, last_active_at: 2.hours.ago.iso8601)
    stub_request(:post, "#{SIDECAR}/v1/conversations/#{@conversation.durable_id}/computer/rebase")
      .to_return(status: 409, body: { error: "cold" }.to_json)

    assert_error_reported(DurableAssistants::PiDurable::Client::Error) do
      assert_no_enqueued_emails do
        with_setting(:alerts, :emails, [ "ops@example.test" ]) do
          with_current_image do
            assert_equal :failed, @computer.refresh_image.dig(:sprites, @conversation.id, :status)
          end
        end
      end
    end

    assert_requested :post, "#{SIDECAR}/v1/conversations/#{@conversation.durable_id}/computer/rebase", times: 1
    assert_not @computer.reload.held?
  end

  test "read timeout (no_answer) is not retried, records nothing, emails no operator, and releases hold" do
    assert_operator DurableAssistants::PiDurable::Client::REBASE_READ_TIMEOUT, :>, 540
    stub_sprite_state(state: "running", image: NEWER, last_active_at: 2.hours.ago.iso8601)
    stub_request(:post, "#{SIDECAR}/v1/conversations/#{@conversation.durable_id}/computer/rebase")
      .to_raise(Net::ReadTimeout)

    report = assert_error_reported(DurableAssistants::PiDurable::Client::Error) do
      assert_no_enqueued_emails do
        with_setting(:alerts, :emails, [ "ops@example.test" ]) do
          with_current_image do
            assert_equal :failed, @computer.refresh_image.dig(:sprites, @conversation.id, :status)
          end
        end
      end
    end

    assert_equal 503, report.error.status
    assert_equal "no_answer", report.error.category
    assert_requested :post, "#{SIDECAR}/v1/conversations/#{@conversation.durable_id}/computer/rebase", times: 1
    assert_equal NEWER, @conversation.reload.sprite_image
    assert_not @computer.reload.held?
  end

  test "409 image_not_pulled skips without failing, short-circuits later sprites, and reports once with image and count" do
    second = @agent.conversations.create!(parent: @conversation, root: @conversation, durable_id: "convo-second", request_id: "r-convo-second").tap do
      it.update!(last_message_at: 30.minutes.ago, replied_at: 30.minutes.ago)
      it.record_sprite_image(NEWER)
    end
    stub_sprite_state(state: "stopped", image: NEWER, last_active_at: 2.hours.ago.iso8601)
    stub_request(:get, "#{SIDECAR}/v1/conversations/#{second.durable_id}/computer")
      .with(query: hash_including(computer: @computer.name))
      .to_return(body: { waking: nil, state: "stopped", image: NEWER, lastActiveAt: 2.hours.ago.iso8601 }.to_json)
    stub_request(:post, "#{SIDECAR}/v1/conversations/#{@conversation.durable_id}/computer/rebase")
      .to_return(status: 409, body: { error: "image_not_pulled" }.to_json)

    result = nil
    report = assert_error_reported(RuntimeError) do
      assert_no_enqueued_emails do
        with_setting(:alerts, :emails, [ "ops@example.test" ]) do
          with_current_image do
            result = @computer.refresh_image
          end
        end
      end
    end

    assert_equal({ status: :skipped, reason: :image_not_pulled }, result.dig(:sprites, @conversation.id))
    assert_equal({ status: :skipped, reason: :image_not_pulled }, result.dig(:sprites, second.id))
    assert report.handled
    assert_includes report.error.message, CURRENT
    assert_includes report.error.message, "2"
    assert_equal({ image: CURRENT, count: 2 }, report.context.except(:rails, :controller, :job))
    assert_requested :post, %r{/computer/rebase\z}, times: 1
    assert_equal NEWER, @conversation.reload.sprite_image
    assert_equal NEWER, second.reload.sprite_image
    assert_not @computer.reload.held?
  end

  test "other 409 categories like sprite_not_rebaseable still fail and report Client::Error" do
    stub_sprite_state(state: "stopped", image: NEWER, last_active_at: 2.hours.ago.iso8601)
    stub_request(:post, "#{SIDECAR}/v1/conversations/#{@conversation.durable_id}/computer/rebase")
      .to_return(status: 409, body: { error: "sprite_not_rebaseable" }.to_json)

    report = assert_error_reported(DurableAssistants::PiDurable::Client::Error) do
      with_current_image do
        assert_equal :failed, @computer.refresh_image.dig(:sprites, @conversation.id, :status)
      end
    end

    assert_equal 409, report.error.status
    assert_equal "sprite_not_rebaseable", report.error.category
    assert_not @computer.reload.held?
  end

  test "invalid last_active_at timestamp reports ArgumentError and skips refresh conservatively" do
    stub_sprite_state(state: "stopped", image: NEWER, last_active_at: "not-a-timestamp")

    report = assert_error_reported(ArgumentError) do
      with_current_image do
        assert_equal({ status: :skipped, reason: :recently_active }, @computer.refresh_image.dig(:sprites, @conversation.id))
      end
    end
    assert report.handled
    assert_equal({ computer_id: @computer.id }, report.context.except(:rails, :controller, :job))
  end

  private
    def with_current_image(&block)
      with_setting(:pi_durable, :computer_image, CURRENT, &block)
    end

    def stub_sprite_state(state:, image:, last_active_at: nil, &on_request)
      stub_request(:get, "#{SIDECAR}/v1/conversations/#{@conversation.durable_id}/computer")
        .with(query: hash_including(computer: @computer.name))
        .to_return do
          on_request&.call
          { body: { waking: nil, state: state, image: image, lastActiveAt: last_active_at }.compact.to_json }
        end
    end

    def stub_sprite_action(action, body:, &verify)
      stub_request(:post, "#{SIDECAR}/v1/conversations/#{@conversation.durable_id}/computer/#{action}")
        .to_return do
          verify&.call
          @events << action.to_s
          { status: 200, body: body.to_json }
        end
    end
end
