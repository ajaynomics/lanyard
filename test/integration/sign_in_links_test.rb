require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/passbolt_test_helper"

# A sign-in from someone outside the install (a client's lawyer, say) that
# goes straight into the vault, never through an agent or a chat
# (docs/passwords.md, "From someone outside"). The agent asks for a link to an
# empty entry, the person approves every time, the outsider types the
# sign-in on a page of its own, and the agent hears only whether it was
# filled.
class SignInLinksTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include ActiveJob::TestHelper
  include PassboltTestHelper

  # What the outsider types: each must reach passbolt-save's standard input
  # and nothing else.
  USERNAME = "outside-user-8812@example.com"
  SECRET = "harbour-lantern-5521-only-on-stdin"
  ACCOUNT = "ACCT-77310442"
  MARKERS = [ USERNAME, SECRET, ACCOUNT ].freeze
  QUESTION_TYPED = "Name of your first pet?"
  ANSWER_TYPED = "otter-quay-9034-answer"
  FILE_MARK = "requisition-mark-6624"
  FILE_BYTES = "%PDF-1.4\n#{FILE_MARK}\n\xFF\x00".b

  setup do
    @access = Rails.application.config.x.access
    @previous_emails = @access[:emails]
    @access[:emails] = %w[ alice@example.com ]
    install_sidecar_settings
    install_fake_passbolt(password: "")
    @alice = create_user(name: "Alice")
    @agent = @alice.agents.sole
    @agent.create_computer!(provider: "sprites", state: "on")
    @conversation = create_conversation(@agent)
    @submissions = []
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return { |request|
      @submissions << JSON.parse(request.body)
      { status: 202, body: { id: @submissions.size, status: "queued" }.to_json }
    }
  end
  teardown do
    @access[:emails] = @previous_emails
    travel_back
    remove_fake_passbolt
    remove_sidecar_settings
  end

  test "an agent with the saved sign-ins has the tool, and an agent stays within its tool limit" do
    assert @agent.conversation.tool("ask_outside_for_sign_in"), "looked up"
    assert_operator @agent.tool_count, :<=, Agent::TOOL_LIMIT
    with_setting(:passbolt, :url, nil) { assert_nil @agent.reload.conversation.tool("ask_outside_for_sign_in") }
  end

  test "the card asks every time, even where the install approves everything, and never offers Always" do
    with_setting(:app, :approvals, "everything") do
      assert_equal "waiting", invoke("ask_outside_for_sign_in", { "name" => "Bank" })["status"]
      invocation = @conversation.invocations.sole
      assert invocation.awaiting_person?
      assert_empty invocation.always_choices, "never Always"
      assert_raises(ArgumentError) { invocation.approve!(by: @alice, always: "agent") }
      assert_empty passbolt_calls, "nothing is looked up before the person answers"

      assert_equal "waiting", invoke("ask_outside_for_sign_in", { "name" => "Bank" }, call_id: "toolu_2")["status"], "and the next one too"
    end
  end

  test "approved, an empty entry gets a single link lasting 30 minutes, and the agent gets only the link and its expiry" do
    done = issue_link
    assert_equal %w[ expiresAt link ], done["result"].keys.sort
    assert_match %r{\Ahttp://localhost/sign_in_links/[A-Za-z0-9]{32,64}\z}, done["result"]["link"]
    link = @conversation.sign_in_links.sole
    assert_in_delta 30.minutes.from_now, Time.iso8601(done["result"]["expiresAt"]), 5
    assert_in_delta 30.minutes.from_now, link.expires_at, 5
    assert_equal [ "7f0c", "Bank" ], [ link.entry_id, link.name ]
    token = done["result"]["link"].split("/").last
    assert_not_includes link.attributes.to_json, token, "only its digest is kept"
    assert_equal link, SignInLink.find_by_token(token)
  end

  # The tool is looked up, so the model calls it by name once tool_search finds it.
  test "looked up, an approved call makes the link" do
    assert_includes @conversation.lookup_tools.map(&:tool_name), "ask_outside_for_sign_in"
    used = { "name" => "Bank" }

    assert_equal "waiting", invoke("ask_outside_for_sign_in", used)["status"], "it asks"
    invocation = @conversation.invocations.sole
    assert_equal :approval, invocation.asks
    assert_empty invocation.always_choices, "never Always"
    invocation.approve!(by: @alice)
    invoke("ask_outside_for_sign_in", used)
    perform_enqueued_jobs(only: InvocationCallJob)
    done = invoke("ask_outside_for_sign_in", used)

    assert_not done["isError"], done.to_json
    assert_match %r{\Ahttp://localhost/sign_in_links/[A-Za-z0-9]{32,64}\z}, done["result"]["link"]
    link = @conversation.sign_in_links.sole
    assert_equal [ invocation, "7f0c", "Bank" ], [ link.invocation, link.entry_id, link.name ]
  end

  test "a non-empty entry is refused at tool time, saying the owner must empty it first, and makes no link" do
    remove_fake_passbolt
    install_fake_passbolt # it has a password
    done = issue_link
    assert done["isError"]
    assert_match "already has a password", done.to_json
    assert_match "empty it first", done.to_json
    assert_empty @conversation.sign_in_links
    assert_no_match "SAVE", passbolt_calls, "nothing is written"
  end

  test "an entry that is not shared with the agent is refused" do
    done = issue_link(name: "Brokerage")
    assert done["isError"]
    assert_match "Nothing called Brokerage", done.to_json
    assert_empty @conversation.sign_in_links
  end

  test "its page says when the link closes at 8 am in the agent's zone, named in words" do
    @agent.update!(time_zone: "Eastern Time (US & Canada)")
    travel_to Time.utc(2026, 12, 8, 12, 30) do
      path = link_path_from(issue_link)
      as_visitor do
        get path
        assert_select "p.muted", text: "This link works once, until Tue 8 Dec, 8 am Eastern time."
        assert_select "p.muted", text: /\bE[SD]?T\b/, count: 0
      end
    end
  end

  test "its page says when the link closes at 9:10 pm in the agent's zone, named in words" do
    @agent.update!(time_zone: "Eastern Time (US & Canada)")
    travel_to Time.utc(2026, 12, 8, 1, 40) do
      path = link_path_from(issue_link)
      as_visitor do
        get path
        assert_select "p.muted", text: "This link works once, until Mon 7 Dec, 9:10 pm Eastern time."
        assert_select "p.muted", text: /\bE[SD]?T\b/, count: 0
      end
    end
  end

  test "opening the link shows a plain form and does not use it up; its page keeps no copy and gives no referrer" do
    path = link_path_from(issue_link)
    as_visitor do
      get path
      assert_response :success
      get path
      assert_response :success, "a mail scanner's fetch leaves it for the person"
      assert_select "form[action='#{path}/fill'][method=post][autocomplete=off]" do
        assert_select "input[name='sign_in[username]'][autocomplete=off]"
        assert_select "input[type=password][name='sign_in[password]'][autocomplete=off]"
        assert_select "input[name='sign_in[account]'][autocomplete=off]"
      end
      assert_match "Bank", response.body
      assert_select "script", 0, "no scripts, ours or anyone's"
      assert_includes response.headers["Cache-Control"], "no-store"
      assert_equal "no-referrer", response.headers["Referrer-Policy"]
    end
    assert_nil @conversation.sign_in_links.sole.used_at
  end

  test "a submit writes to the vault on standard input only: never argv, the log, a row, a job or the thread" do
    path = link_path_from(issue_link)
    log = capture_log do
      as_visitor do
        get path
        post "#{path}/fill", params: { sign_in: { username: USERNAME, password: SECRET, account: ACCOUNT } }
        assert_response :success
        assert_match "Saved", response.body
        MARKERS.each { assert_not_includes response.body, it }
      end
    end

    saves = passbolt_calls.lines.grep(/\ASAVE /)
    assert_equal [ "SAVE ARGS fill\n" ], saves.grep(/\ASAVE ARGS/), "one write, in fill mode, with nothing secret in its arguments"
    input = JSON.parse(saves.grep(/\ASAVE INPUT/).sole.delete_prefix("SAVE INPUT "))
    assert_equal({ "id" => "7f0c", "username" => USERNAME, "password" => SECRET, "account" => ACCOUNT }, input)
    assert_match "AS the shared user", passbolt_calls

    assert_match "SignInLinks::FillsController#create", log, "the log was read"
    jobs = enqueued_jobs.inspect
    perform_enqueued_jobs(only: SignInLinkReportJob)
    assert_match "filled", @submissions.sole["content"]
    rows = every_row
    MARKERS.each do |marker|
      assert_not_includes log, marker
      assert_not_includes rows, marker
      assert_not_includes jobs, marker
      assert_not_includes @submissions.to_json, marker
      assert_not_includes passbolt_calls.lines.grep_v(/\ASAVE INPUT/).join, marker
    end
    link = @conversation.sign_in_links.sole
    assert_equal "filled", link.outcome
    assert link.used_at
  end

  test "a used link is refused, and nothing is written twice" do
    path = link_path_from(issue_link)
    as_visitor { fill(path) }
    as_visitor do
      get path
      assert_response :gone
      assert_match "already been used", response.body
      fill(path)
      assert_response :gone
    end
    assert_equal 1, passbolt_calls.scan("SAVE ARGS").size
  end

  test "an expired link is refused, and the agent hears it expired unused" do
    path = link_path_from(issue_link)
    travel SignInLink::LASTS + 1.second
    as_visitor do
      get path
      assert_response :gone
      assert_match "expired", response.body
      fill(path)
      assert_response :gone
    end
    assert_no_match "SAVE", passbolt_calls

    perform_enqueued_jobs(only: SignInLinkExpiryJob)
    perform_enqueued_jobs(only: SignInLinkReportJob)
    assert_equal "expired", @conversation.sign_in_links.sole.outcome
    assert_match "expired unused", @submissions.sole["content"]
  end

  test "a submit from a second browser after the first is refused" do
    path = link_path_from(issue_link)
    first, second = open_session, open_session
    first.get path
    second.get path
    assert_equal [ 200, 200 ], [ first.response.status, second.response.status ]

    first.post "#{path}/fill", params: { sign_in: { username: USERNAME, password: SECRET } }
    second.post "#{path}/fill", params: { sign_in: { username: "other@example.com", password: "another-try" } }
    assert_equal 200, first.response.status
    assert_equal 410, second.response.status
    assert_match "already been used", second.response.body
    assert_equal 1, passbolt_calls.scan("SAVE ARGS").size
    assert_no_match "another-try", passbolt_calls
  end

  test "its card says when the link closes at 8 am in the agent's zone, named in words" do
    @agent.update!(time_zone: "Eastern Time (US & Canada)")
    travel_to Time.utc(2026, 12, 8, 12, 30) do
      issue_link
      sign_in_via_ajent(name: "Alice", subject: "sub-alice", email: "alice@example.com")
      @conversation.messages.create!(entry_key: "e1", entry_id: 1, role: "assistant", content: "Here is a link.",
        tool_calls: [ { "id" => "toolu_1", "name" => "ask_outside_for_sign_in", "arguments" => { "name" => "Bank" } } ])
      get conversation_path(@conversation)

      assert_select ".sign-in-link", text: /Works once, until Tue 8 Dec, 8 am Eastern time\. #{@agent} sends it on\./
      assert_select ".sign-in-link", text: /\bE[SD]?T\b/, count: 0
    end
  end

  test "its card says when the link closes at 9:10 pm in the agent's zone, named in words" do
    @agent.update!(time_zone: "Eastern Time (US & Canada)")
    travel_to Time.utc(2026, 12, 8, 1, 40) do
      issue_link
      sign_in_via_ajent(name: "Alice", subject: "sub-alice", email: "alice@example.com")
      @conversation.messages.create!(entry_key: "e1", entry_id: 1, role: "assistant", content: "Here is a link.",
        tool_calls: [ { "id" => "toolu_1", "name" => "ask_outside_for_sign_in", "arguments" => { "name" => "Bank" } } ])
      get conversation_path(@conversation)

      assert_select ".sign-in-link", text: /Works once, until Mon 7 Dec, 9:10 pm Eastern time\. #{@agent} sends it on\./
      assert_select ".sign-in-link", text: /\bE[SD]?T\b/, count: 0
    end
  end

  test "the person revokes the link from its card; then it is refused and the agent hears it was not filled" do
    path = link_path_from(issue_link)
    sign_in_via_ajent(name: "Alice", subject: "sub-alice", email: "alice@example.com")
    @conversation.messages.create!(entry_key: "e1", entry_id: 1, role: "assistant", content: "Here is a link.",
      tool_calls: [ { "id" => "toolu_1", "name" => "ask_outside_for_sign_in", "arguments" => { "name" => "Bank" } } ])
    get conversation_path(@conversation)
    link = @conversation.sign_in_links.sole
    assert_select ".sign-in-link", text: /Works once, until/
    assert_select "form[action='#{conversation_sign_in_link_path(@conversation, link)}'] button", text: "Revoke"

    delete conversation_sign_in_link_path(@conversation, link)
    assert_response :see_other
    assert_equal "revoked", link.reload.outcome
    assert_equal @alice, link.revoked_by

    as_visitor do
      get path
      assert_response :gone
      assert_match "revoked", response.body
    end
    perform_enqueued_jobs(only: SignInLinkReportJob)
    assert_match "not filled", @submissions.sole["content"]
    assert_match "revoked", @submissions.sole["content"]
  end

  test "a failed write is said plainly, the link can't be tried again, and the agent hears it was not filled" do
    path = link_path_from(issue_link)
    fail_passbolt_save!
    report = nil
    as_visitor do
      report = assert_error_reported(RuntimeError) { fill(path) }
      assert_response :bad_gateway
      assert_match "could not be saved", response.body
      fill(path)
      assert_response :gone
    end
    link = @conversation.sign_in_links.sole
    assert report.handled
    assert_includes report.error.message, "DurableAssistants::Passbolt::Error"
    assert_equal({ sign_in_link_id: link.id, operation: "fill", exit_status: 1 }, report.context.except(:rails, :controller, :job))
    MARKERS.each { assert_not_includes report.inspect, it }
    assert_equal 1, passbolt_calls.scan("SAVE ARGS").size
    assert_equal "failed", link.outcome
    perform_enqueued_jobs(only: SignInLinkReportJob)
    assert_match "not filled", @submissions.sole["content"]
    MARKERS.each { assert_not_includes @submissions.to_json, it }
  end

  test "a sign-in link for a new entry refuses an existing name and never calls update" do
    invoke("ask_outside_for_sign_in", { "name" => "Library", "site" => "https://library.example/" })
    invocation = @conversation.invocations.sole
    link, token = SignInLink.issue!(invocation, entry_id: nil, name: "Bank", address: "https://bank.example/")
    path = sign_in_link_path(token)

    reports = nil
    as_visitor do
      reports = capture_error_reports do
        fill(path)
      end
      assert_response :bad_gateway
      assert_match "could not be saved", response.body
    end

    assert_equal 1, reports.size
    report = reports.sole
    assert_equal({ sign_in_link_id: link.id, operation: "save", reason: "already_saved" }, report.context.except(:rails, :controller, :job))
    assert_no_match(/^SAVE ARGS/, passbolt_calls)
    assert_equal "failed", link.reload.outcome
  end

  test "a blank username or password asks again without using the link up" do
    path = link_path_from(issue_link)
    as_visitor do
      post "#{path}/fill", params: { sign_in: { username: USERNAME, password: "" } }
      assert_response :unprocessable_entity
      assert_match "Type the username and password", response.body
      MARKERS.each { assert_not_includes response.body, it }
      fill(path)
      assert_response :success
    end
    assert_equal 1, passbolt_calls.scan("SAVE ARGS").size
  end

  # A page that sends no referrer posts its form with Origin "null"; Rails'
  # check of the browser's own Sec-Fetch-Site still turns away another site.
  test "with forgery protection on, the page's own form posts and another site's does not" do
    path = link_path_from(issue_link)
    with_forgery_protection do
      as_visitor do
        post "#{path}/fill", params: { sign_in: { username: USERNAME, password: SECRET } }, headers: { "Origin" => "https://elsewhere.example", "Sec-Fetch-Site" => "cross-site" }
        assert_not response.successful?
        assert_no_match "SAVE", passbolt_calls
        post "#{path}/fill", params: { sign_in: { username: USERNAME, password: SECRET } }, headers: { "Origin" => "null", "Sec-Fetch-Site" => "same-origin" }
        assert_response :success
      end
    end
  end

  # Ask #5: a secure form the person fills from a text or an email. The link
  # can make the entry itself, given its site, and takes security questions
  # and files besides the sign-in.
  test "with no entry yet, a link given the site makes one, with its security questions, on standard input only" do
    done = issue_link(name: "LifeLabs", site: "https://my.lifelabs.com/login")
    assert_not done["isError"], done.to_json
    link = @conversation.sign_in_links.sole
    assert_equal [ nil, "LifeLabs", "https://my.lifelabs.com/login" ], [ link.entry_id, link.name, link.address ]
    path = link_path_from(done)
    as_visitor do
      get path
      assert_match "LifeLabs", response.body
      assert_select "input[name='sign_in[answers][0][question]'][autocomplete=off]"
      assert_select "input[type=password][name='sign_in[answers][0][answer]'][autocomplete=off]"
      post "#{path}/fill", params: { sign_in: { username: USERNAME, password: SECRET,
        answers: { "0" => { question: QUESTION_TYPED, answer: ANSWER_TYPED }, "1" => { question: "", answer: "" } } } }
      assert_response :success
      [ *MARKERS, ANSWER_TYPED ].each { assert_not_includes response.body, it }
    end

    saves = passbolt_calls.lines.grep(/\ASAVE /)
    assert_equal [ "SAVE ARGS \n" ], saves.grep(/\ASAVE ARGS/), "a new entry, nothing secret in its arguments"
    input = JSON.parse(saves.grep(/\ASAVE INPUT/).sole.delete_prefix("SAVE INPUT "))
    assert_equal({ "name" => "LifeLabs", "uri" => "https://my.lifelabs.com/login", "username" => USERNAME, "password" => SECRET,
      "answers" => [ { "question" => QUESTION_TYPED, "answer" => ANSWER_TYPED } ] }, input)
    assert_equal "filled", link.reload.outcome
    assert_not_includes every_row, ANSWER_TYPED
    perform_enqueued_jobs(only: SignInLinkReportJob)
    assert_match "filled", @submissions.sole["content"]
    assert_not_includes @submissions.to_json, ANSWER_TYPED
  end

  test "without a site, a missing entry is still refused" do
    assert_match "Nothing called LifeLabs", issue_link(name: "LifeLabs").to_json
    assert_empty @conversation.sign_in_links
  end

  test "security answers typed for an empty entry go with its sign-in to the vault, never the log; a half-typed one asks again" do
    path = link_path_from(issue_link)
    log = capture_log do
      as_visitor do
        post "#{path}/fill", params: { sign_in: { username: USERNAME, password: SECRET,
          answers: { "0" => { question: "Street?", answer: "" } } } }
        assert_response :unprocessable_entity
        assert_match "Type an answer for each question", response.body
        post "#{path}/fill", params: { sign_in: { username: USERNAME, password: SECRET, account: ACCOUNT,
          answers: { "0" => { question: QUESTION_TYPED, answer: ANSWER_TYPED }, "1" => { question: "", answer: "" } } } }
        assert_response :success
      end
    end
    assert_match "SignInLinks::FillsController#create", log, "the log was read"
    assert_not_includes log, ANSWER_TYPED
    input = JSON.parse(passbolt_calls.lines.grep(/\ASAVE INPUT/).sole.delete_prefix("SAVE INPUT "))
    assert_equal({ "id" => "7f0c", "username" => USERNAME, "password" => SECRET, "account" => ACCOUNT,
      "answers" => [ { "question" => QUESTION_TYPED, "answer" => ANSWER_TYPED } ] }, input)
  end

  test "attached files are kept sealed and never shown back, and the agent saves one on its computer" do
    path = link_path_from(issue_link)
    as_visitor do
      get path
      assert_select "form[enctype='multipart/form-data'] input[type=file][name='sign_in[files][]'][multiple]"
      post "#{path}/fill", params: { sign_in: { username: USERNAME, password: SECRET, files: [ upload("requisition.pdf", FILE_BYTES) ] } }
      assert_response :success
      assert_not_includes response.body, FILE_MARK
    end
    link = @conversation.sign_in_links.sole
    assert_equal "filled", link.outcome
    assert_equal [ [ "requisition.pdf", "application/pdf", FILE_BYTES.bytesize ] ], link.files.map { it.values_at("name", "type", "size") }
    assert_not_includes every_row, FILE_MARK, "sealed in its row"
    assert_no_match FILE_MARK, passbolt_calls, "never sent to the password manager"

    perform_enqueued_jobs(only: SignInLinkReportJob)
    assert_match "requisition.pdf", @submissions.sole["content"]
    assert_match "save_sign_in_file", @submissions.sole["content"]
    assert_not_includes @submissions.to_json, FILE_MARK

    used = { "name" => "Bank", "file_name" => "requisition.pdf" }
    invoke("save_sign_in_file", used, call_id: "toolu_9")
    perform_enqueued_jobs(only: InvocationCallJob)
    done = invoke("save_sign_in_file", used, call_id: "toolu_9")
    assert_not done["isError"], done.to_json
    assert_equal({ "name" => "requisition.pdf", "type" => "application/pdf", "size" => FILE_BYTES.bytesize }, done.dig("result", "file"))
    assert_not_includes done.to_json, FILE_MARK, "the call names the file; its bytes go to the computer"
    assert_equal FILE_BYTES.b, @conversation.invocations.find_by!(call_id: "toolu_9").download_file
  end

  test "of several files attached, the agent saves the one it names, and a name not attached is refused" do
    path = link_path_from(issue_link)
    as_visitor do
      post "#{path}/fill", params: { sign_in: { username: USERNAME, password: SECRET,
        files: [ upload("requisition.pdf", FILE_BYTES), upload("letter.pdf", "a second letter") ] } }
      assert_response :success
    end

    { "toolu_7" => "letter.pdf", "toolu_8" => "lease.pdf" }.each do |call_id, file_name|
      used = { "name" => "Bank", "file_name" => file_name }
      invoke("save_sign_in_file", used, call_id: call_id)
      perform_enqueued_jobs(only: InvocationCallJob)
      done = invoke("save_sign_in_file", used, call_id: call_id)
      if file_name == "letter.pdf"
        assert_equal "letter.pdf", done.dig("result", "file", "name"), done.to_json
        assert_equal "a second letter".b, @conversation.invocations.find_by!(call_id: call_id).download_file
      else
        assert done["isError"]
        assert_match "No file called lease.pdf", done.to_json
      end
    end
  end

  test "a file nobody attached is refused by name" do
    used = { "name" => "Bank", "file_name" => "requisition.pdf" }
    invoke("save_sign_in_file", used, call_id: "toolu_9")
    perform_enqueued_jobs(only: InvocationCallJob)
    done = invoke("save_sign_in_file", used, call_id: "toolu_9")
    assert done["isError"]
    assert_match "No file called requisition.pdf", done.to_json
  end

  test "too many or too large files ask again without using the link up" do
    path = link_path_from(issue_link)
    as_visitor do
      post "#{path}/fill", params: { sign_in: { username: USERNAME, password: SECRET,
        files: (SignInLink::MOST_FILES + 1).times.map { upload("page-#{it}.pdf", FILE_BYTES) } } }
      assert_response :unprocessable_entity
      assert_match "Attach up to #{SignInLink::MOST_FILES} files", response.body
      post "#{path}/fill", params: { sign_in: { username: USERNAME, password: SECRET,
        files: [ upload("big.pdf", "x" * (SignInLink::MOST_BYTES + 1)) ] } }
      assert_response :unprocessable_entity
      fill(path)
      assert_response :success
    end
    assert_equal 1, passbolt_calls.scan("SAVE ARGS").size
  end

  test "an unknown or malformed token is not found, and an address may open 30 a minute and send 10" do
    as_visitor do
      get "/sign_in_links/#{"x" * 40}"
      assert_response :not_found
      29.times { get "/sign_in_links/nope" }
      get "/sign_in_links/nope"
      assert_response :too_many_requests

      10.times { post "/sign_in_links/nope/fill", params: { sign_in: { username: "a", password: "b" } } }
      assert_response :not_found
      post "/sign_in_links/nope/fill", params: { sign_in: { username: "a", password: "b" } }
      assert_response :too_many_requests
    end
  end

  private
    def invoke(tool, arguments, call_id: "toolu_1")
      post "/agent/invocations", params: invocation_payload(@conversation, tool: tool, arguments: arguments, call_id: call_id),
        headers: rails_bearer, as: :json
      response.parsed_body
    end

    # The agent asks, the person approves, the call runs: its outcome.
    def issue_link(name: "Bank", site: nil)
      arguments = { "name" => name, "site" => site }.compact
      invoke("ask_outside_for_sign_in", arguments)
      @conversation.invocations.sole.approve!(by: @alice)
      invoke("ask_outside_for_sign_in", arguments)
      perform_enqueued_jobs(only: InvocationCallJob)
      invoke("ask_outside_for_sign_in", arguments)
    end

    def upload(name, bytes)
      file = Tempfile.new([ File.basename(name, ".*"), File.extname(name) ], binmode: true)
      file.write(bytes)
      file.rewind
      Rack::Test::UploadedFile.new(file.path, "application/pdf", true, original_filename: name)
    end

    def link_path_from(done) = URI(done.dig("result", "link")).path

    def fill(path) = post("#{path}/fill", params: { sign_in: { username: USERNAME, password: SECRET, account: ACCOUNT } })

    def as_visitor
      saved = cookies.to_hash
      reset!
      yield
    ensure
      reset!
      saved.each { |name, value| cookies[name] = value }
    end

    def every_row
      connection = ActiveRecord::Base.connection
      connection.tables.map { connection.select_all("SELECT * FROM #{connection.quote_table_name(it)}").to_a }.to_json
    end

    def with_forgery_protection
      previous, ActionController::Base.allow_forgery_protection = ActionController::Base.allow_forgery_protection, true
      yield
    ensure
      ActionController::Base.allow_forgery_protection = previous
    end

    def capture_log
      output = StringIO.new
      logger = ActiveSupport::Logger.new(output)
      previous = Rails.logger
      Rails.logger = ActiveSupport::BroadcastLogger.new(previous, logger)
      ActionController::Base.logger = Rails.logger
      yield
      output.string
    ensure
      Rails.logger = previous
      ActionController::Base.logger = previous
    end
end
