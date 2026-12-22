require "test_helper"
require_relative "../test_helpers/agent_test_helper"

class SubmissionQueryCountTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  PROD_MODELS = YAML.safe_load_file(Rails.root.join("config/pi_durable.yml")).dig("shared", "models").freeze

  setup do
    install_sidecar_settings
    @saved_models = Rails.application.config.x.pi_durable[:models]
    @saved_default_model = Rails.application.config.x.pi_durable[:default_model]
    @saved_model_limits = Rails.application.config.x.pi_durable[:model_limits]
    Rails.application.config.x.pi_durable[:models] = PROD_MODELS
    Rails.application.config.x.pi_durable[:default_model] = "anthropic/claude-opus-5-5"

    sign_in_via_ajent(email: "operator@example.test", name: "Nora")
    @user = User.find_by!(oidc_sub: "42") # tenancy-ok: the signed-in person
    @workspace = @user.workspaces.sole
    @agent = @user.agents.sole
  end

  teardown do
    Rails.application.config.x.pi_durable[:models] = @saved_models
    Rails.application.config.x.pi_durable[:default_model] = @saved_default_model
    Rails.application.config.x.pi_durable[:model_limits] = @saved_model_limits
    remove_sidecar_settings
  end

  test "posting a submission keeps history constant and avoids per-model credential queries" do
    conv_5 = seed_history(5)
    conv_10 = seed_history(10)

    counts_5 = measure_post_submission(conv_5)
    counts_10 = assert_queries_match(/FROM "credentials"/i, count: 1) do
      measure_post_submission(conv_10)
    end

    assert_operator counts_10[:all], :<=, counts_5[:all],
      "expected total queries not to grow with doubled history (5 => #{counts_5[:all]}, 10 => #{counts_10[:all]})"
    assert_operator counts_10[:uncached], :<=, counts_5[:uncached],
      "expected uncached queries not to grow with doubled history (5 => #{counts_5[:uncached]}, 10 => #{counts_10[:uncached]})"
  end

  test "posting a submission with model_limits off-rules queries credentials once across all models" do
    Rails.application.config.x.pi_durable[:model_limits] = { "fable" => "off", "gpt" => "off" }
    conv = seed_history(1)

    assert_queries_match(/FROM "credentials"/i, count: 1) do
      measure_post_submission(conv)
    end
  end

  test "posting a submission builds the agent definition once and skips empty cancellation updates" do
    Rails.application.config.x.pi_durable[:model_limits] = { "fable" => "off", "gpt" => "off" }
    conv = seed_history(1)

    counts = assert_queries_match(/FROM "connector_moves"/i, count: 1) do
      assert_no_queries_match(/FROM "memory_lines"/i) do
        assert_queries_match(/FROM "credentials"/i, count: 1) do
          assert_no_queries_match(/\AUPDATE "helpers"/i) do
            assert_no_queries_match(/\AUPDATE "workflow_runs"/i) do
              measure_post_submission(conv)
            end
          end
        end
      end
    end

    assert_operator counts[:all], :<=, 100,
      "expected <= 100 total SQL queries when definition is reused, got #{counts[:all]} (uncached=#{counts[:uncached]})"
  end

  test "posting a submission does not scale SQL queries with direct reports" do
    counts_3 = measure_post_submission(seed_agent_with_reports(3))
    counts_6 = measure_post_submission(seed_agent_with_reports(6))

    assert_operator counts_6[:all], :<=, counts_3[:all],
      "expected total queries not to grow when direct reports double (3 => #{counts_3[:all]}, 6 => #{counts_6[:all]})"
    assert_operator counts_6[:uncached], :<=, counts_3[:uncached],
      "expected uncached queries not to grow when direct reports double (3 => #{counts_3[:uncached]}, 6 => #{counts_6[:uncached]})"
  end

  test "preparing and acknowledging a submission avoids N+1 document reads" do
    conv_2 = seed_changed_documents(2)
    conv_4 = seed_changed_documents(4)

    counts_2 = count_queries { Conversation::Submission.prepare(conv_2, "Check canvas", request_id: "docs-2", when_busy: "steer") }
    counts_4 = count_queries { Conversation::Submission.prepare(conv_4, "Check canvas", request_id: "docs-4", when_busy: "steer") }

    assert_operator counts_4[:all], :<=, counts_2[:all],
      "expected prepare total queries not to grow when changed documents double (2 => #{counts_2[:all]}, 4 => #{counts_4[:all]})"
    assert_operator counts_4[:uncached], :<=, counts_2[:uncached],
      "expected prepare uncached queries not to grow when changed documents double (2 => #{counts_2[:uncached]}, 4 => #{counts_4[:uncached]})"

    post_conv = seed_changed_documents(4)
    assert_no_queries_match(/"documents"\."title"/i) do
      measure_post_submission(post_conv)
    end
  end

  private
    def seed_history(count)
      agent = @user.start_agent("Thread #{count} #{SecureRandom.hex(4)}", workspace: @workspace)
      conv = agent.conversation
      durable_id = "sub-n1-h-#{count}-#{SecureRandom.hex(4)}"
      conv.update!(durable_id: durable_id, last_entry_id: count * 3)

      count.times do |i|
        base = i * 3 + 1
        conv.messages.create!(entry_key: "u-#{durable_id}-#{i}", entry_id: base, role: "user", content: "Hello #{i}", author: @user, request_id: "req-#{durable_id}-#{i}")
        call_id = "call-#{durable_id}-#{i}"
        conv.messages.create!(entry_key: "a-#{durable_id}-#{i}", entry_id: base + 1, role: "assistant", content: "Checking #{i}", tool_calls: [ { "id" => call_id, "name" => "list_notes", "arguments" => {} } ])
        conv.messages.create!(entry_key: "r-#{durable_id}-#{i}", entry_id: base + 2, role: "toolResult", tool_call_id: call_id, tool_name: "list_notes", content: "ok")
        conv.invocations.create!(task_id: "t-#{durable_id}-#{i}", call_id: call_id, tool_name: "list_notes", arguments: {}, digest: "d-#{durable_id}-#{i}", state: :succeeded)
        conv.invocations.create!(task_id: "card-#{durable_id}-#{i}", call_id: "card-#{durable_id}-#{i}", tool_name: "ask_person", arguments: { "question" => "Question #{i}?" }, digest: "cd-#{durable_id}-#{i}", state: :awaiting_person, expires_at: 1.day.from_now)
      end
      conv
    end

    def seed_agent_with_reports(report_count)
      manager = @user.start_agent("Manager #{report_count} #{SecureRandom.hex(4)}", workspace: @workspace)
      manager.concourse_agents.create!(organization: "acme", handle: "acme/manager-#{manager.id}", client_id: "cid-m-#{manager.id}", client_secret: "sec-m-#{manager.id}", status: "admitted")
      report_count.times do |i|
        report = @user.start_agent("Report #{report_count}-#{i} #{SecureRandom.hex(4)}", workspace: @workspace)
        report.update!(parent_id: manager.id)
        report.concourse_agents.create!(organization: "acme", handle: "acme/report-#{report.id}", client_id: "cid-r-#{report.id}", client_secret: "sec-r-#{report.id}", status: "admitted")
      end
      manager.conversation.tap { it.update!(durable_id: "sub-n1-r-#{report_count}-#{SecureRandom.hex(4)}") }
    end

    def seed_changed_documents(doc_count)
      agent = @user.start_agent("Docs #{doc_count} #{SecureRandom.hex(4)}", workspace: @workspace)
      doc_count.times do |i|
        doc = agent.documents.create!(title: "Plan #{i}", kind: "markdown")
        doc.revise("Agent draft #{i}\n", by: "agent")
        doc.revise("Person edit #{i}\n", by: "person")
      end
      agent.conversation.tap { it.update!(durable_id: "sub-n1-d-#{doc_count}-#{SecureRandom.hex(4)}") }
    end

    def measure_post_submission(conversation)
      req_id = "sub-req-#{SecureRandom.hex(6)}"
      next_entry = conversation.last_entry_id.to_i + 1
      stub_sidecar_for(conversation, req_id: req_id, next_entry: next_entry)

      counts = count_queries do
        post conversation_submissions_path(conversation), params: { content: "New message", request_id: req_id }, as: :turbo_stream
      end
      assert_response :success
      counts
    end

    def stub_sidecar_for(conversation, req_id:, next_entry:)
      stub_request(:post, "#{SIDECAR}/v1/conversations/#{conversation.durable_id}/submissions")
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: { id: "s-#{req_id}", status: "running" }.to_json)
      stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/#{Regexp.escape(conversation.durable_id)}/entries})
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: {
          entries: [ { id: "e-#{req_id}", entryId: next_entry, role: "user", content: "New message", requestId: req_id, author: { userId: @user.id.to_s } } ],
          cursor: next_entry, more: false
        }.to_json)
      stub_request(:get, "#{SIDECAR}/v1/models")
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: {
          models: PROD_MODELS.map { { id: it, name: it, thinkingLevels: %w[ off low medium high ] } },
          signedIn: %w[ anthropic anthropic-api openai-codex openai-chatgpt google-ai-ultra ]
        }.to_json)
    end

    def count_queries
      all = 0
      uncached = 0
      subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |_name, _start, _finish, _id, payload|
        next if payload[:name].in?(%w[ SCHEMA TRANSACTION ])
        next if payload[:sql].match?(/\A\s*(BEGIN|COMMIT|ROLLBACK|SAVEPOINT|RELEASE)/i)
        all += 1
        uncached += 1 unless payload[:cached]
      end
      yield
      { all: all, uncached: uncached }
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
    end
end
