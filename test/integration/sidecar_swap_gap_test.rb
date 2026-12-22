require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# A deploy swaps the agent container with no overlap: one sidecar owns the store (bin/agent-container). For a
# moment the old one, stopping, answers 503 not_ready and passes nothing on; then its socket is gone until the new
# one serves. Rails' callers meanwhile ride that gap out: nothing reaches the error tracker (GlitchTip 2409). A gap still there five minutes on is an outage, and is reported once.
class SidecarSwapGapTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include ActiveJob::TestHelper

  # bin/agent-container's own answer while its sidecar stops (NOT_READY_BODY).
  NOT_READY = { status: 503, body: { error: "not_ready" }.to_json }.freeze
  CATALOGUE = { body: { models: [ { id: "anthropic/claude-sonnet-5-5", name: "Claude Sonnet 5.5" } ], signedIn: [] }.to_json }.freeze

  setup do
    @saved_cache, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new
    install_sidecar_settings
    @alice = create_user(name: "Alice", email: "operator@example.test")
    @agent = @alice.agents.sole
    @conversation = create_conversation(@agent)
    @scope = { actorId: @alice.id.to_s, workspaceId: @agent.id.to_s }
    @models = "#{SIDECAR}/v1/models"
    @entries = "#{SIDECAR}/v1/conversations/12/entries"
    @t0 = Time.utc(2026, 12, 19, 3, 0, 0)
  end

  teardown do
    Rails.cache = @saved_cache
    remove_sidecar_settings
  end

  test "the old sidecar's 503 not_ready is the sidecar not there; any other 503 stays a plain Error" do
    stub_request(:get, @models).to_return(**NOT_READY)
    error = assert_raises(DurableAssistants::PiDurable::Client::Unavailable) { client.models }
    assert_equal [ 503, "not_ready" ], [ error.status, error.category ]

    stub_request(:get, @models).to_return(status: 503, body: { error: "model_unavailable" }.to_json)
    error = assert_raises(DurableAssistants::PiDurable::Client::Error) { client.models }
    assert_equal DurableAssistants::PiDurable::Client::Error, error.class
  end

  test "a whole swap, not_ready then no socket then back, reports nothing from the catalogue, a sync job or a sync ping" do
    travel_to(@t0) do
      gap(NOT_READY) { every_caller }
    end
    travel_to(@t0 + 20.seconds) do
      gap(Errno::ENOENT) { every_caller }
    end
    travel_to(@t0 + 40.seconds) do
      stub_request(:get, @models).to_return(**CATALOGUE)
      stub_request(:get, @entries).with(query: hash_including({}))
        .to_return(body: { entries: [ { id: "1", entryId: 1, role: "assistant", content: "Back." } ], cursor: 1, more: false }.to_json)
      assert_no_error_reported do
        ModelCatalog.new.choices
        ConversationSyncJob.perform_now(@conversation)
      end
      assert_requested :get, @models, times: 3 # once in each part of the gap, and once back
      assert_equal [ "Back." ], @conversation.messages.pluck(:content), "the next sync pulls what the gap missed"
    end
  end

  test "a sync job the sidecar isn't there for is not tried again on a clock: the next ping pulls it" do
    gap(Errno::ECONNREFUSED) do
      assert_no_enqueued_jobs(only: ConversationSyncJob) do
        assert_no_error_reported { ConversationSyncJob.perform_now(@conversation) }
      end
    end
  end

  # A sync job runs only after a ping's pull failed, so the gap's start is cleared by the next pull
  # that succeeds, wherever it runs. Else the next deploy's first miss, a day on, reads as a five-minute outage.
  test "a gap ended by a ping's own pull leaves nothing behind: the next deploy's gap a day on reports nothing" do
    travel_to(@t0) do
      gap(Errno::ENOENT) { assert_no_error_reported { ConversationSyncJob.perform_now(@conversation) } }
    end
    travel_to(@t0 + 40.seconds) do
      stub = stub_request(:get, @entries).with(query: hash_including({}))
        .to_return(body: { entries: [ { id: "1", entryId: 1, role: "assistant", content: "Back." } ], cursor: 1, more: false }.to_json)
      assert_no_enqueued_jobs(only: ConversationSyncJob) do
        post "/agent/syncs", params: @scope.merge(conversationId: "12"), headers: rails_bearer, as: :json
      end
      assert_response :no_content
      remove_request_stub(stub)
    end
    travel_to(@t0 + 1.day) do
      gap(Errno::ENOENT) { assert_no_error_reported { ConversationSyncJob.perform_now(@conversation) } }
    end
  end

  test "a socket missing during a swap is no error; any other failure to read it is reported at once" do
    with_setting(:pi_durable, :sidecar_url, "unix:///tmp/missing-#{SecureRandom.hex(6)}.sock") do
      assert_no_error_reported { assert_equal "socket-unavailable", client.models_cache_generation }
    end

    with_setting(:pi_durable, :sidecar_url, "unix://#{Rails.root.join("Gemfile")}/sidecar.sock") do
      report = assert_error_reported(Errno::ENOTDIR) { assert_equal "socket-unavailable", client.models_cache_generation }
      assert report.handled
    end
  end

  test "a gap still there five minutes on is an outage: the catalogue and the sync job each report it once" do
    stub_request(:get, @models).to_raise(Errno::ENOENT)
    stub_request(:get, @entries).with(query: hash_including({})).to_raise(Errno::ENOENT)
    travel_to(@t0) do
      assert_no_error_reported { ModelCatalog.new.choices; ConversationSyncJob.perform_now(@conversation) }
    end
    travel_to(@t0 + 6.minutes) do
      reports = capture_error_reports(DurableAssistants::PiDurable::Client::Unavailable) do
        ModelCatalog.new.choices
        ConversationSyncJob.perform_now(@conversation)
      end
      assert_equal 2, reports.size, reports.map(&:context).inspect
      assert reports.all?(&:handled)
    end
    travel_to(@t0 + 7.minutes) do
      assert_no_error_reported { ModelCatalog.new.choices; ConversationSyncJob.perform_now(@conversation) }
    end
  end

  test "any other sidecar error is not the gap: the catalogue reports it at once, and a sync job keeps its tries" do
    stub_request(:get, @models).to_return(status: 503, body: { error: "model_unavailable" }.to_json)
    report = assert_error_reported(DurableAssistants::PiDurable::Client::Error) { ModelCatalog.new.choices }
    assert_equal DurableAssistants::PiDurable::Client::Error, report.error.class

    stub_request(:get, @entries).with(query: hash_including({})).to_return(status: 500)
    assert_enqueued_with(job: ConversationSyncJob, args: [ @conversation ]) { ConversationSyncJob.perform_now(@conversation) }
  end

  private
    def client = DurableAssistants::PiDurable::Client.new

    def gap(failure)
      models = stub_request(:get, @models)
      entries = stub_request(:get, @entries).with(query: hash_including({}))
      [ models, entries ].each { failure.is_a?(Hash) ? it.to_return(**failure) : it.to_raise(failure) }
      yield
    ensure
      remove_request_stub(models)
      remove_request_stub(entries)
    end

    def every_caller
      assert_no_error_reported do
        ModelCatalog.new.choices
        ConversationSyncJob.perform_now(@conversation)
        post "/agent/syncs", params: @scope.merge(conversationId: "12"), headers: rails_bearer, as: :json
        assert_response :no_content
      end
    end
end
