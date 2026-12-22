# Her owner, Alice, texts Jane from CELL to change something in one of their
# Google accounts. Her model is scripted (EvalScriptedRun); the text callback,
# the thread, the ledger, the connector and its jobs are real, and Google is a
# fake each test file stubs (FakeGmail, FakeGoogleCalendar), so nothing
# reaches Google.
module EvalGoogleByText
  extend ActiveSupport::Concern

  NOON = Time.utc(2026, 12, 8, 20)
  CELL = "6045550199"

  included do
    setup do
      install_sidecar_settings
      install_voipms_settings
      record_outbound
      @listed = []
      @google_scopes = {}
      stub_voipms do |form|
        listed = @listed.select { it["id"] == form["sms"] }
        form["method"] == "getSMS" && listed.any? ? { status: "success", sms: listed } : { status: "no_sms" }
      end
      @owner = create_user(name: "Alice")
      @jane = @owner.agents.sole
      @jane.update!(name: "Jane", time_zone: "Pacific Time (US & Canada)", phone_number: "6475550123")
      ApprovalPhone.create!(user: @owner, agent: @jane, number: CELL, confirmed_at: NOON - 1.day, texts_agreed_at: NOON - 1.day)
      @conversation = create_conversation(@jane)
      @told = []
      stub_request(:post, "#{AgentTestHelper::SIDECAR}/v1/conversations/12/submissions").to_return { |request|
        @told << JSON.parse(request.body)
        { status: 202, body: { id: @told.size, status: "queued" }.to_json } }
      stub_request(:get, %r{\A#{AgentTestHelper::SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
      stub_request(:get, %r{\A#{AgentTestHelper::SIDECAR}/v1/conversations/12(\?.*)?\z}).to_return(body: { status: "idle", failure: nil, pendingInputs: [] }.to_json)
      stub_request(:post, %r{\A#{AgentTestHelper::SIDECAR}/v1/conversations/12/(wake|cancellations|cancel)}).to_return(status: 202, body: "{}")
    end

    teardown do
      stop_recording_outbound
      remove_voipms_settings
      remove_sidecar_settings
    end
  end

  # The owner's connector of `kind`, core for her. Without an explicit legacy
  # `scope:`, the connector keeps config/connectors.yml's oauth_scope and the
  # fake Google API grants `token` only that gallery scope.
  def connect_google(kind, token = "access-#{kind}", scope: nil)
    connector = with_google_app do
      attributes = McpServer.gallery_attributes(kind)
      granted = scope || attributes.fetch(:oauth_scope)
      @google_scopes[token] = granted
      @owner.mcp_servers.create!(name: kind.to_s, **attributes, **(scope ? { oauth_scope: scope } : {}), refreshed_at: Time.current,
        oauth_tokens: { "access_token" => token, "refresh_token" => "refresh-1", "expires_at" => 1.hour.from_now.to_i, "scope" => granted })
    end
    make_core(@jane, connector)
  end

  # Her call, as the sidecar makes it, run as the ledger runs it.
  def called(call_id, tool, arguments)
    invocation = with_google_app { calls(call_id, tool, arguments) }
    with_google_app { perform_enqueued_jobs(only: InvocationCallJob) }
    invocation.reload
  end

  def texts(body, from: CELL, id: "900")
    @listed << { "id" => id, "date" => Time.current.utc.strftime("%Y-%m-%d %H:%M:%S"), "type" => "1",
                 "did" => @jane.phone_number, "contact" => from, "message" => body }
    perform_enqueued_jobs(only: TextReceiveJob) do
      ApprovalTextReplyJob.perform_now(id, from: from, to: @jane.phone_number, body: body, at: Time.current)
    end
    assert_match body, @told.last["content"]
  end

  # Her owner answers the approval she texted with its YES and code.
  def approves_by_text(id: "950")
    perform_enqueued_jobs(only: ApprovalTextJob)
    code = sent_texts.last.body[/Reply YES (\d{4})/, 1] or flunk("no approval text: #{sent_texts.map(&:body).inspect}")
    @listed << { "id" => id, "date" => Time.current.utc.strftime("%Y-%m-%d %H:%M:%S"), "type" => "1",
                 "did" => @jane.phone_number, "contact" => CELL, "message" => "YES #{code}" }
    perform_enqueued_jobs(only: [ ApprovalTextReplyJob, TextReceiveJob, ApprovalTextJob ]) do
      ApprovalTextReplyJob.perform_now(id, from: CELL, to: @jane.phone_number, body: "YES #{code}", at: Time.current)
    end
  end

  def with_google_app
    x = Rails.application.config.x
    saved, x.connectors = x.connectors, x.connectors.to_h.deep_merge(apps: { google: { client_id: "instance-id", client_secret: "instance-secret" } })
    yield
  ensure
    x.connectors = saved
  end
end
