require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Payments by one-time card from a person's Link wallet (docs/payments.md).
# The person approves each one in Link's app, never here and never "always";
# Link is never sent an approval policy. The card goes to the sidecar once,
# for the browser, and never into the model's result, the ledger or the logs.
# A card that won't be used is closed at Link: on expiry, on failure, and when
# the person cancels. Link here is a stand-in at the HTTP boundary.
class LinkPaymentsTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include ActiveJob::TestHelper

  NUMBER = "4000056655665556"
  # Letters, not digits: a made-up CVC that no timestamp or id in the log can contain by chance.
  CVC = "cvc-xq"
  API = DurableAssistants::Link::API
  SIGN_IN = DurableAssistants::Link::SIGN_IN
  ARGUMENTS = { "amount" => 2450, "currency" => "usd", "payee" => "Corner Books", "checkout_url" => "https://shop.example.com/checkout",
    "reason" => "Two paperbacks the person asked for this morning." }.freeze

  setup do
    install_sidecar_settings
    @link = Rails.application.config.x.link
    Rails.application.config.x.link = { client_id: "lwlpk_example", client_name: "Lanyard", test_mode: true }
    @alice = create_user(name: "Alice")
    @agent = @alice.agents.sole
    @agent.update!(tool_names: @agent.tool_names + [ "pay_by_card" ])
    # The card goes to the screen's browser, so the agent has a screen (Computer#screen?).
    @agent.create_computer!(provider: "sprites", state: "on")
    @conversation = create_conversation(@agent)
    @alice.update!(link_session: { "access_token" => "access-1", "refresh_token" => "refresh-1", "expires_at" => 2.days.from_now.to_i,
      "connected_at" => Time.current.to_i })
    @sent, @ids = [], {}
    stub_request(:post, "#{API}/spend_requests").to_return do |request|
      @sent << (body = JSON.parse(request.body))
      id = @ids[body["idempotency_key"]] ||= "lsrq_#{@ids.size + 1}"
      json(id: id, status: "pending_approval", approval_url: "https://app.link.com/approve/#{id}")
    end
  end
  teardown do
    Rails.application.config.x.link = @link
    remove_sidecar_settings
  end

  test "the tool is off until a person switches it on, and is there only where the install has Link" do
    assert @agent.conversation.tool("pay_by_card")
    assert_nil @alice.personal_workspace.agents.create!(@agent.attributes.slice(*%w[ instructions model ]).merge(user: @alice, name: "Other")).conversation.tool("pay_by_card"), "off for every agent at first"
    Rails.application.config.x.link = {}
    assert_nil @agent.reload.conversation.tool("pay_by_card")
  end

  test "without a connected wallet the call is refused before anyone is asked, and Link hears nothing" do
    @alice.update!(link_session: nil)
    reply = invoke
    assert_equal "done", reply["status"]
    assert reply["isError"]
    assert_match "hasn't connected a Link wallet", reply["result"].to_s
    assert_nil @conversation.invocations.sole.payment_request
    assert_not_requested :any, /link\.com/
  end

  test "a person connects their own wallet with Link's phrase, and disconnecting ends the access at Link too" do
    @alice.update!(link_session: nil)
    stub_request(:post, "#{SIGN_IN}/device/code").to_return(json(device_code: "dev-1", user_code: "apple-banana", expires_in: 600,
      verification_uri: "https://app.link.com/device/setup", verification_uri_complete: "https://app.link.com/device/setup?code=apple-banana"))
    stub_request(:post, "#{SIGN_IN}/device/token").to_return(json({ error: "authorization_pending" }, http: 400),
      json(access_token: "access-2", refresh_token: "refresh-2", expires_in: 3600))
    stub_request(:post, "#{SIGN_IN}/device/revoke").to_return(json({}))
    sign_in_as @alice

    post settings_wallet_path
    follow_redirect!
    assert_select "#wallet_sign_in", text: /apple-banana/
    assert_select "#wallet_sign_in a[href=?]", "https://app.link.com/device/setup?code=apple-banana", count: 1
    assert_requested(:post, "#{SIGN_IN}/device/code", headers: { "Accept" => "application/json" }) do
      form = URI.decode_www_form(it.body).to_h
      form.values_at("client_id", "connection_label", "scope") == [ "lwlpk_example", "Lanyard", DurableAssistants::Link::SCOPE ]
    end

    patch settings_wallet_path
    follow_redirect!
    assert_select ".flash[role=alert]", text: /hasn’t had the phrase yet/
    assert_not @alice.reload.wallet_connected?

    patch settings_wallet_path
    assert @alice.reload.wallet_connected?
    assert_not_includes @alice.read_attribute_before_type_cast(:link_session).to_s, "refresh-2", "kept encrypted"

    delete settings_wallet_path
    assert_requested(:post, "#{SIGN_IN}/device/revoke") { it.body.include?("token=refresh-2") }
    assert_nil @alice.reload.link_session
  end

  # Each finished sign-in is one more "Lanyard" under Apps and agents in
  # Link's app, and only the one this install keeps can be revoked from here.
  test "a wallet already connected is not connected again, from a page left open since or pressed twice" do
    stub_request(:post, "#{SIGN_IN}/device/code").to_return(json(device_code: "dev-2", user_code: "cherry-date", expires_in: 600,
      verification_uri: "https://app.link.com/device/setup"))
    stub_request(:post, "#{SIGN_IN}/device/token").to_return(json(access_token: "access-2", refresh_token: "refresh-2", expires_in: 3600))
    sign_in_as @alice

    post settings_wallet_path
    assert_not_requested :post, "#{SIGN_IN}/device/code"
    assert_equal "refresh-1", @alice.reload.link_session["refresh_token"], "the connection Link knows is the one kept"
    follow_redirect!
    assert_select ".flash", text: /already connected/

    patch settings_wallet_path
    assert_redirected_to settings_wallet_path
    assert_not_requested :post, "#{SIGN_IN}/device/token"
    assert_equal "refresh-1", @alice.reload.link_session["refresh_token"]
  end

  test "Start again after the phrase was entered at Link keeps that connection rather than making a second" do
    @alice.update!(link_session: { "device_code" => "dev-1", "phrase" => "apple-banana", "url" => "https://app.link.com/device/setup",
      "expires_at" => 10.minutes.from_now.to_i })
    stub_request(:post, "#{SIGN_IN}/device/code").to_return(json(device_code: "dev-2", user_code: "cherry-date", expires_in: 600,
      verification_uri: "https://app.link.com/device/setup"))
    stub_request(:post, "#{SIGN_IN}/device/token").to_return(json(access_token: "access-2", refresh_token: "refresh-2", expires_in: 3600))
    sign_in_as @alice

    post settings_wallet_path
    assert_not_requested :post, "#{SIGN_IN}/device/code"
    assert_equal "refresh-2", @alice.reload.link_session["refresh_token"]
    assert_requested(:post, "#{SIGN_IN}/device/token") { it.body.include?("device_code=dev-1") }
    follow_redirect!
    assert_select ".flash", text: /Connected/
  end

  test "Start again before the phrase was entered starts a new sign-in" do
    @alice.update!(link_session: { "device_code" => "dev-1", "phrase" => "apple-banana", "url" => "https://app.link.com/device/setup",
      "expires_at" => 10.minutes.from_now.to_i })
    stub_request(:post, "#{SIGN_IN}/device/code").to_return(json(device_code: "dev-2", user_code: "cherry-date", expires_in: 600,
      verification_uri: "https://app.link.com/device/setup"))
    stub_request(:post, "#{SIGN_IN}/device/token").to_return(json({ error: "authorization_pending" }, http: 400))
    sign_in_as @alice

    post settings_wallet_path
    follow_redirect!
    assert_select "#wallet_sign_in", text: /cherry-date/
    assert_select "#wallet_sign_in a[href=?]", "https://app.link.com/device/setup", count: 1
    assert_equal "dev-2", @alice.reload.link_session["device_code"]
  end

  test "an install that names no client or test mode shows Link its own name and asks for real cards" do
    Rails.application.config.x.link = { client_id: "lwlpk_example" }
    @alice.update!(link_session: nil)
    stub_request(:post, "#{SIGN_IN}/device/code").to_return(json(device_code: "dev-1", user_code: "apple-banana", expires_in: 600,
      verification_uri: "https://app.link.com/device/setup"))
    sign_in_as @alice

    post settings_wallet_path
    assert_requested(:post, "#{SIGN_IN}/device/code") { URI.decode_www_form(it.body).to_h["connection_label"] == DurableAssistants.config(:app, :name) }

    @alice.update!(link_session: { "access_token" => "access-1", "refresh_token" => "refresh-1", "expires_at" => 2.days.from_now.to_i,
      "connected_at" => Time.current.to_i })
    stub_link("pending_approval")
    invoke
    payment = @conversation.invocations.sole.payment_request
    2.times { payment.advance }
    assert_equal false, @sent.sole["test"]
    assert_requested(:post, "#{API}/spend_requests", headers: { "Authorization" => "Bearer access-1", "Accept" => "application/json" })
    assert_requested(:get, "#{API}/spend_requests/lsrq_1", headers: { "Authorization" => "Bearer access-1" }) { it.body.blank? }
  end

  test "Start again after Link turned the phrase down starts a new sign-in, and Link out of reach drops nothing" do
    waiting = { "device_code" => "dev-1", "phrase" => "apple-banana", "url" => "https://app.link.com/device/setup",
      "expires_at" => 10.minutes.from_now.to_i }
    @alice.update!(link_session: waiting)
    stub_request(:post, "#{SIGN_IN}/device/code").to_return(json(device_code: "dev-2", user_code: "cherry-date", expires_in: 600,
      verification_uri: "https://app.link.com/device/setup"))
    stub_request(:post, "#{SIGN_IN}/device/token").to_return(json({ error: "access_denied" }, http: 400))
    sign_in_as @alice

    post settings_wallet_path
    assert_equal "dev-2", @alice.reload.link_session["device_code"]

    @alice.update!(link_session: waiting)
    stub_request(:post, "#{SIGN_IN}/device/token").to_timeout
    report = assert_error_reported(RuntimeError) { post settings_wallet_path }
    assert report.handled
    assert_includes report.error.message, "DurableAssistants::Link::Error"
    assert_equal @alice.id, report.context[:user_id]
    assert_not_includes report.inspect, "dev-1"
    follow_redirect!
    assert_select ".flash[role=alert]", text: /Couldn't reach Link/
    assert_equal "dev-1", @alice.reload.link_session["device_code"]
  end

  # Link is asked outside the lock, so a second tab can connect while this
  # one waits for Link's answer: the connection that loses is revoked at
  # Link, never kept as a second "Lanyard" there.
  test "a sign-in that finishes after another tab connected is revoked at Link, and the first connection kept" do
    @alice.update!(link_session: { "device_code" => "dev-1", "phrase" => "apple-banana", "url" => "https://app.link.com/device/setup",
      "expires_at" => 10.minutes.from_now.to_i })
    alice = @alice
    stub_request(:post, "#{SIGN_IN}/device/token").to_return do
      alice.class.find(alice.id).update!(link_session: { "access_token" => "access-other", "refresh_token" => "refresh-other",
        "expires_at" => 1.hour.from_now.to_i, "connected_at" => Time.current.to_i })
      json(access_token: "access-2", refresh_token: "refresh-2", expires_in: 3600)
    end
    revoke = stub_request(:post, "#{SIGN_IN}/device/revoke").with(body: hash_including("token" => "refresh-2")).to_return(json({}))
    sign_in_as @alice

    patch settings_wallet_path

    assert_requested revoke
    assert_equal "refresh-other", @alice.reload.link_session["refresh_token"]
  end

  test "a failed Link revoke on disconnect reports to Rails.error, alerts the person, and keeps the wallet connected" do
    stub_request(:post, "#{SIGN_IN}/device/revoke").to_return(json({ error: "unavailable" }, http: 503))
    sign_in_as @alice

    assert_error_reported(DurableAssistants::Link::Error) do
      delete settings_wallet_path
    end
    follow_redirect!
    assert_select ".flash[role=alert]"
    assert @alice.reload.wallet_connected?, "wallet stays connected locally when Link failed to revoke"
    assert_equal "refresh-1", @alice.link_session["refresh_token"]
  end

  test "a failed Link revoke on a surplus sign-in reports to Rails.error and does not report success" do
    @alice.update!(link_session: { "device_code" => "dev-1", "phrase" => "apple-banana", "url" => "https://app.link.com/device/setup",
      "expires_at" => 10.minutes.from_now.to_i })
    alice = @alice
    stub_request(:post, "#{SIGN_IN}/device/token").to_return do
      alice.class.find(alice.id).update!(link_session: { "access_token" => "access-other", "refresh_token" => "refresh-other",
        "expires_at" => 1.hour.from_now.to_i, "connected_at" => Time.current.to_i })
      json(access_token: "access-2", refresh_token: "refresh-2", expires_in: 3600)
    end
    stub_request(:post, "#{SIGN_IN}/device/revoke").with(body: hash_including("token" => "refresh-2")).to_return(json({ error: "unavailable" }, http: 503))
    sign_in_as @alice

    assert_error_reported(DurableAssistants::Link::Error) do
      patch settings_wallet_path
    end
    follow_redirect!
    assert_select ".flash[role=alert]"
    assert_equal "refresh-other", @alice.reload.link_session["refresh_token"]
  end

  test "approved in Link, the card reaches the sidecar once and nowhere else, and the charge settles it" do
    stub_link("pending_approval", "approved", "succeeded")
    log = capture_log do
      assert_equal "waiting", invoke["status"]
      payment = @conversation.invocations.sole.payment_request
      assert payment.requested?
      assert_enqueued_with(job: PaymentRequestJob, args: [ payment ])

      assert_equal PaymentRequest::ASK_EVERY, payment.advance
      created = @sent.sole
      assert_equal({ "amount" => 2450, "currency" => "usd", "merchant_name" => "Corner Books", "merchant_url" => "https://shop.example.com/checkout",
        "credential_type" => "card", "request_approval" => true, "test" => true }, created.except("idempotency_key", "context"))
      assert_operator created["context"].length, :>=, 100
      assert_match "Two paperbacks", created["context"]
      assert payment.reload.waiting?
      assert_in_delta 30.minutes.from_now, payment.expires_at, 5

      assert_equal PaymentRequest::ASK_EVERY, payment.advance, "still waiting for the person"
      assert_equal PaymentRequest::WATCH_EVERY, payment.advance
      assert payment.reload.approved?
      assert_equal [ "visa", "4242" ], [ payment.card_brand, payment.card_last4 ]
      assert @conversation.invocations.sole.approved?
      assert_nil @conversation.invocations.sole.approval, "approved in Link, not here"

      invoke
      perform_enqueued_jobs(only: InvocationCallJob)
      done = invoke
      assert_equal({ "status" => "done", "isError" => false, "pay" => true,
        "result" => { "paying" => "$24.50", "to" => "Corner Books", "card" => "Visa ending 4242", "site" => "shop.example.com" } }, done)

      post "/agent/cards", params: redeem, headers: rails_bearer, as: :json
      assert_response :ok
      assert_equal({ "number" => NUMBER, "cvc" => CVC, "exp_month" => 12, "exp_year" => 2030, "name" => "Alice Example",
        "postal_code" => "94110", "site" => "shop.example.com" }, response.parsed_body)
      assert_equal "no-store", response.headers["Cache-Control"]
      post "/agent/cards", params: redeem, headers: rails_bearer, as: :json
      assert_response :gone, "once only"

      assert_nil payment.advance, "charged"
      assert payment.reload.paid?
      [ payment.reload.attributes, @conversation.invocations.sole.attributes, invoke ].each { assert_not_includes it.to_json, NUMBER }
    end
    assert_match "Sidecar::CardsController#create", log, "the log was read"
    assert_not_includes log, NUMBER
    assert_not_includes log, CVC
  end

  test "it waits for Link even where the install approves everything, and is never offered Always" do
    stub_link
    with_setting(:app, :approvals, "everything") do
      assert_equal "waiting", invoke["status"]
    end
    assert_empty @conversation.invocations.sole.always_choices
    assert_nil @conversation.invocations.sole.approval
  end

  # Needs you, and the card the phone and the Watch read, show the payment as
  # its own card does, never the amount in cents the agent passed (#263).
  test "Needs you shows the amount and the payee" do
    stub_link
    invoke
    invocations = @conversation.invocations.order(:id)
    assert_equal %w[ pay_by_card ], invocations.map(&:tool_name)

    sign_in_as @alice
    get approvals_path
    invocations.each do |invocation|
      assert_equal "Approve a payment in Link? · $24.50 to Corner Books",
        css_select("##{ActionView::RecordIdentifier.dom_id(invocation, :waiting)} .conversation-row__preview").text, invocation.tool_name
      fields = Invocation::Card.new(invocation).as_json[:fields]
      assert_equal [ "$24.50 to Corner Books", "shop.example.com", ARGUMENTS["reason"] ], fields.pluck(:text), invocation.tool_name
    end
  end

  test "the card says where it stands in each state, and offers Cancel only while it is open" do
    stub_link
    invoke
    invocation = @conversation.invocations.sole
    payment = invocation.payment_request
    payment.update!(link_id: "lsrq_1", approval_url: "https://app.link.com/approve/lsrq_1", expires_at: 30.minutes.from_now)
    {
      "requested" => [ "Approve $24.50 to Corner Books in Link", "Sending it to Link", [ "Cancel" ] ],
      "waiting" => [ "Approve $24.50 to Corner Books in Link", "Approve it in the Link app on your phone by", [ "Open in Link", "Cancel" ] ],
      "approved" => [ "Approved: $24.50 to Corner Books", "A one-time card for this amount", [ "Cancel the card" ] ],
      "paid" => [ "Paid $24.50 to Corner Books", "Charged once", [] ],
      "declined" => [ "Payment declined", "You declined it in Link", [] ],
      "expired" => [ "Payment expired", "wasn’t approved within 30 minutes", [] ],
      "canceled" => [ "Payment cancelled", "Cancelled by Alice", [] ],
      "failed" => [ "Payment failed", "Link refused it (card_declined). The card is closed at Link.", [] ]
    }.each do |state, (title, status, buttons)|
      payment.update_columns(state: state, decided_by: "Alice", failure: "Link refused it (card_declined)",
        card_brand: "visa", card_last4: ("4242" if state.in?(%w[ approved failed ])), card_valid_until: 12.hours.from_now)
      html = Nokogiri::HTML5.fragment(ApplicationController.render(partial: "invocations/invocation", locals: { invocation: invocation.reload }))
      assert_equal title, html.at_css(".payment .ui-card__title").text, state
      assert_includes html.at_css(".payment__status").text.squish, status, state
      assert_equal buttons, html.css(".payment a.button, .payment button").map { it.text.strip }, state
      assert_nil html.at_css("[value=approve]"), "never approved here (#{state})"
      # Its confirm's Cancel doesn't read like "Cancel the card".
      assert_equal "Keep the card", html.at_css("button[data-confirm-dismiss]")["data-confirm-dismiss"] if state == "approved"
    end
  end

  test "the card shows the amount in its currency, the card as Link names it, and a failure as one sentence" do
    stub_link
    invoke
    invocation = @conversation.invocations.sole
    payment = invocation.payment_request
    shown = ->(**columns) do
      payment.update_columns(columns)
      html = Nokogiri::HTML5.fragment(ApplicationController.render(partial: "invocations/invocation", locals: { invocation: invocation.reload }))
      [ html.at_css(".payment .ui-card__title").text, html.at_css(".payment__status").text.squish, html.css(".payment dd").map { it.text.squish } ]
    end

    title, _, fields = shown.(state: "paid", amount: 2450, currency: "jpy", card_brand: "visa", card_last4: "4242")
    assert_equal "Paid 2,450 JPY to Corner Books", title, "yen has no minor unit"
    assert_includes fields, "Visa ending 4242"
    assert_equal "Paid $24.50 to Corner Books", shown.(currency: "USD").first, "the currency in any case"
    assert_includes shown.(card_brand: nil).last, "Card ending 4242", "a card Link gives no brand for"
    assert_not shown.(card_last4: nil).last.any? { it.include?("ending") }, "no card before Link gives one"

    assert_equal "Link refused it.", shown.(state: "failed", failure: nil)[1], "a failure Link gave no words for"
    assert_equal "Declined by the bank.", shown.(failure: "Declined by the bank.")[1], "a sentence keeps its own stop"
  end

  test "not approved within Link's 30 minutes, it is closed at Link and the call says nothing was paid" do
    stub_link("pending_approval")
    invoke
    payment = @conversation.invocations.sole.payment_request
    payment.advance
    travel 31.minutes do
      assert_nil payment.advance
    end
    assert payment.reload.expired?
    assert_requested :post, "#{API}/spend_requests/lsrq_1/cancel"
    assert @conversation.invocations.sole.failed?
    assert_match "within 30 minutes", @conversation.invocations.sole.error
  end

  test "when Link fails to close an expired or failed card, close! reports to Rails.error and leaves the request open to retry" do
    stub_link("pending_approval")
    invoke
    payment = @conversation.invocations.sole.payment_request
    payment.advance
    stub_request(:post, "#{API}/spend_requests/lsrq_1/cancel").to_return(json({ error: { code: "unavailable" } }, http: 503))

    travel 31.minutes do
      assert_error_reported(DurableAssistants::Link::Error) do
        assert_equal PaymentRequest::WATCH_EVERY, payment.advance
      end
      assert payment.reload.waiting?, "stays open while Link still holds the card"
      assert @conversation.invocations.sole.answerable?, "call is not settled as closed until Link closes it"

      stub_request(:post, "#{API}/spend_requests/lsrq_1/cancel").to_return(json(status: "canceled"))
      assert_nil payment.advance
      assert payment.reload.expired?
      assert @conversation.invocations.sole.failed?
    end

    stub_link("approved", { "status" => "approved", "payment_status_details" => { "outcome" => "failure", "decline_code" => "insufficient_funds" } }, id: "lsrq_2")
    invoke(call_id: "toolu_2")
    failed = @conversation.invocations.find_by!(call_id: "toolu_2").payment_request
    2.times { failed.advance }
    stub_request(:post, "#{API}/spend_requests/lsrq_2/cancel").to_return(json({ error: { code: "unavailable" } }, http: 503))

    assert_error_reported(DurableAssistants::Link::Error) do
      assert_equal PaymentRequest::WATCH_EVERY, failed.advance
    end
    assert failed.reload.approved?, "approved card stays open while Link failed to close it"
  end

  test "when Link fails an unanswered request and also fails to close it, the waiting call stays unanswered until Link closes it" do
    stub_link({ "status" => "failed", "status_details" => { "failed" => { "code" => "approval_error" } } })
    stub_request(:post, "#{API}/spend_requests/lsrq_1/cancel").to_return(json({ error: { code: "unavailable" } }, http: 503))
    invoke
    payment = @conversation.invocations.sole.payment_request
    payment.advance

    assert_error_reported(DurableAssistants::Link::Error) do
      assert_equal PaymentRequest::WATCH_EVERY, payment.advance
    end
    assert payment.reload.waiting?, "stays open while Link failed to close it"
    assert @conversation.invocations.sole.reload.answerable?, "waiting call stays unanswered until close succeeds"

    stub_request(:post, "#{API}/spend_requests/lsrq_1/cancel").to_return(json(status: "canceled"))
    assert_nil payment.advance
    assert payment.reload.failed?
    assert @conversation.invocations.sole.reload.failed?
    assert_equal "Link refused it (approval_error)", @conversation.invocations.sole.error
  end

  test "when Link already reports expired or canceled, the request settles and answers the call even when cancel is refused" do
    stub_link("expired")
    stub_request(:post, "#{API}/spend_requests/lsrq_1/cancel").to_return(json({ error: { code: "invalid_state" } }, http: 400))
    invoke
    payment = @conversation.invocations.sole.payment_request
    payment.advance

    assert_nil payment.advance
    assert payment.reload.expired?
    assert @conversation.invocations.sole.reload.failed?
    assert_match "within 30 minutes", @conversation.invocations.sole.error
    assert_not_requested :post, "#{API}/spend_requests/lsrq_1/cancel"

    stub_link("approved", "canceled", id: "lsrq_2")
    stub_request(:post, "#{API}/spend_requests/lsrq_2/cancel").to_return(json({ error: { code: "invalid_state" } }, http: 400))
    invoke(call_id: "toolu_2")
    approved = @conversation.invocations.find_by!(call_id: "toolu_2").payment_request
    2.times { approved.advance }

    assert_nil approved.advance
    assert approved.reload.expired?
    assert_not_requested :post, "#{API}/spend_requests/lsrq_2/cancel"
  end

  test "close retries stop after CLOSE_FOR on a dead token, settle truthfully, and answer the waiting call" do
    stub_link("pending_approval")
    invoke
    payment = @conversation.invocations.sole.payment_request
    payment.advance
    @alice.update!(link_session: nil)

    travel 31.minutes do
      assert_error_reported(DurableAssistants::Link::Error) do
        assert_equal PaymentRequest::WATCH_EVERY, payment.advance
      end
      assert payment.reload.waiting?
      assert @conversation.invocations.sole.reload.answerable?
    end

    travel 31.minutes + PaymentRequest::CLOSE_FOR do
      assert_error_reported(DurableAssistants::Link::Error) do
        assert_nil payment.advance
      end
    end
    assert payment.reload.failed?
    assert_includes payment.failure, PaymentRequest::UNCLOSED
    assert @conversation.invocations.sole.reload.failed?
    assert_includes @conversation.invocations.sole.error, PaymentRequest::UNCLOSED
  end

  test "close retries stop after CLOSE_FOR on an uncloseable card and omit the closed claim on the card" do
    stub_link("approved", "approved")
    invoke
    approved = @conversation.invocations.sole.payment_request
    2.times { approved.advance }
    stub_request(:post, "#{API}/spend_requests/lsrq_1/cancel").to_return(json({ error: { code: "unavailable" } }, http: 503))

    travel PaymentRequest::CARD_LASTS + 1.minute do
      assert_error_reported(DurableAssistants::Link::Error) do
        assert_equal PaymentRequest::WATCH_EVERY, approved.advance
      end
      assert approved.reload.approved?
    end

    travel PaymentRequest::CARD_LASTS + PaymentRequest::CLOSE_FOR + 1.minute do
      assert_error_reported(DurableAssistants::Link::Error) do
        assert_nil approved.advance
      end
    end
    assert approved.reload.failed?
    assert_includes approved.failure, PaymentRequest::UNCLOSED
    html = Nokogiri::HTML5.fragment(ApplicationController.render(partial: "invocations/invocation", locals: { invocation: approved.invocation.reload }))
    status_text = html.at_css(".payment__status").text.squish
    assert_includes status_text, PaymentRequest::UNCLOSED
    assert_not_includes status_text, "The card is closed at Link."
  end

  test "a long Link decline message never pushes UNCLOSED past the 250-character limit" do
    stub_link("approved", {
      "status" => "approved",
      "payment_status_details" => { "outcome" => "failure", "decline_code" => "card_declined" },
      "status_details" => { "failed" => { "next_action" => { "display_message" => "d" * 300 } } }
    })
    invoke
    approved = @conversation.invocations.sole.payment_request
    2.times { approved.advance }
    stub_request(:post, "#{API}/spend_requests/lsrq_1/cancel").to_return(json({ error: { code: "unavailable" } }, http: 503))

    travel PaymentRequest::CARD_LASTS + PaymentRequest::CLOSE_FOR + 1.minute do
      assert_error_reported(DurableAssistants::Link::Error) do
        assert_nil approved.advance
      end
    end
    assert approved.reload.failed?
    assert_includes approved.failure, PaymentRequest::UNCLOSED
    assert_operator approved.failure.length, :<=, 250
    html = Nokogiri::HTML5.fragment(ApplicationController.render(partial: "invocations/invocation", locals: { invocation: approved.invocation.reload }))
    status_text = html.at_css(".payment__status").text.squish
    assert_includes status_text, PaymentRequest::UNCLOSED
    assert_not_includes status_text, "The card is closed at Link."
  end

  test "declined in Link, the call is declined" do
    stub_link("denied")
    invoke
    payment = @conversation.invocations.sole.payment_request
    2.times { payment.advance }
    assert payment.reload.declined?
    assert @conversation.invocations.sole.denied?
    assert_match(/declined pay_by_card/, invoke.dig("result", "error"))
  end

  test "Link failure and action-required statuses return only the failure details" do
    {
      "failed" => { "code" => "approval_error" },
      "requires_action" => { "failure_code" => "check_app", "next_action" => { "display_message" => "Check the Link app." } }
    }.each_with_index do |(status, details), index|
      id = "lsrq_#{index + 1}"
      call_id = "toolu_#{index + 1}"
      stub_link({ "status" => status, "status_details" => { status => details }, "diagnostic" => "not for the agent" }, id: id)
      invoke(call_id: call_id)
      payment = @conversation.invocations.find_by!(call_id: call_id).payment_request
      2.times { payment.advance }

      expected = index.zero? ? "Link refused it (approval_error)" : "Link refused it (check_app): Check the Link app."
      assert payment.reload.failed?
      assert_nil payment.filled_at
      assert_equal({ "status" => "done", "isError" => true, "result" => { "error" => expected } }, invoke(call_id: call_id))
      assert_requested :post, "#{API}/spend_requests/#{id}/cancel"
      assert_not_requested :get, "#{API}/spend_requests/#{id}?include=card"
    end
  end

  test "the person cancels before Link's answer, or an approved card before it is used, and Link closes it first" do
    stub_link("pending_approval")
    sign_in_as @alice
    invoke
    payment = @conversation.invocations.sole.payment_request
    payment.advance
    delete conversation_invocation_payment_path(@conversation, @conversation.invocations.sole)
    assert payment.reload.canceled?
    assert_equal "Alice", payment.decided_by
    assert @conversation.invocations.sole.denied?
    assert_requested :post, "#{API}/spend_requests/lsrq_1/cancel"
    result = invoke
    assert_equal({ "status" => "done", "isError" => true, "result" => { "error" => "Alice cancelled the payment request." } }, result)
    post "/agent/cards", params: redeem, headers: rails_bearer, as: :json
    assert_response :gone
    assert_nil payment.reload.filled_at
    assert_not_requested :get, "#{API}/spend_requests/lsrq_1?include=card"

    stub_link("approved", id: "lsrq_2")
    invoke(call_id: "toolu_2")
    approved = PaymentRequest.where.not(id: payment.id).sole
    2.times { approved.advance }
    assert approved.reload.approved?
    delete conversation_invocation_payment_path(@conversation, approved.invocation)
    assert approved.reload.canceled?
    invoke(call_id: "toolu_2")
    perform_enqueued_jobs(only: InvocationCallJob)
    assert_match "isn't approved in Link", invoke(call_id: "toolu_2")["result"].to_s
    post "/agent/cards", params: redeem(call_id: "toolu_2"), headers: rails_bearer, as: :json
    assert_response :gone
  end

  test "cancelled while it is being sent, the request Link just made is closed too" do
    stub_link("pending_approval")
    invoke
    payment = @conversation.invocations.sole.payment_request
    PaymentRequest.find(payment.id).cancel!(by: @alice)
    assert_nil payment.advance
    assert payment.reload.canceled?
    assert_nil payment.link_id
    assert_requested :post, "#{API}/spend_requests/lsrq_1/cancel"
  end

  test "a Link failure when cancelling a payment reports without leaking tokens and warns the person" do
    stub_link("pending_approval")
    sign_in_as @alice
    invoke
    invocation = @conversation.invocations.sole
    invocation.payment_request.advance
    stub_request(:post, "#{API}/spend_requests/lsrq_1/cancel").to_return(json({ error: { code: "unavailable" } }, http: 503))

    report = assert_error_reported(RuntimeError) do
      delete conversation_invocation_payment_path(@conversation, invocation)
    end

    assert report.handled
    assert_includes report.error.message, "DurableAssistants::Link::Error"
    assert_equal invocation.id, report.context[:invocation_id]
    [ "access-1", "refresh-1" ].each { assert_not_includes report.inspect, it }
    assert_match "Couldn’t cancel it at Link", flash[:alert]
    assert_not invocation.payment_request.reload.canceled?
  end

  test "a card cancelled after the call ran can no longer be collected" do
    stub_link("approved")
    invoke
    payment = @conversation.invocations.sole.payment_request
    2.times { payment.advance }
    invoke
    perform_enqueued_jobs(only: InvocationCallJob)
    assert_equal "done", invoke["status"]
    payment.reload.cancel!(by: @alice)
    post "/agent/cards", params: redeem, headers: rails_bearer, as: :json
    assert_response :gone
    assert_not_requested :get, "#{API}/spend_requests/lsrq_1?include=card"
  end

  test "Link failing or answering too late leaves the card to collect again, once" do
    approve_card
    down = stub_request(:get, "#{API}/spend_requests/lsrq_1?include=card").to_return(json({ error: { code: "unavailable" } }, http: 503))
    invocation = @conversation.invocations.sole
    report = assert_error_reported(RuntimeError) { post "/agent/cards", params: redeem, headers: rails_bearer, as: :json }
    assert report.handled
    assert_includes report.error.message, "DurableAssistants::Link::Error"
    assert_equal invocation.id, report.context[:invocation_id]
    [ NUMBER, CVC, "access-1", "refresh-1" ].each { assert_not_includes report.inspect, it }
    assert_response :bad_gateway
    assert_not @conversation.invocations.sole.result.key?("filled"), "a failure spends nothing"
    remove_request_stub(down)

    while_fetching(-> { travel Tool::SignInWithSavedPassword::FETCH_WITHIN + 1.second }) do
      post "/agent/cards", params: redeem, headers: rails_bearer, as: :json
    end
    assert_response :gone, "a card later than the sidecar waits is not handed over"
    assert_nil @conversation.invocations.sole.payment_request.filled_at, "nor shown as typed in"

    post "/agent/cards", params: redeem, headers: rails_bearer, as: :json
    assert_response :ok
    assert_equal NUMBER, response.parsed_body["number"]
    assert @conversation.invocations.sole.payment_request.filled_at
    post "/agent/cards", params: redeem, headers: rails_bearer, as: :json
    assert_response :gone
  end

  test "of two collections of a card at once only one gets it" do
    approve_card
    invocation = @conversation.invocations.sole
    asked, other = false, nil
    while_fetching(-> { next if asked; asked = true; other = Invocation.find(invocation.id).redeem_card }) do
      post "/agent/cards", params: redeem, headers: rails_bearer, as: :json
    end
    assert_equal NUMBER, other&.fetch("number"), "the one asked while the first was fetching"
    assert_response :gone
  end

  # Link may take its open and read timeouts; the sidecar waits SIGN_IN_WAIT_MS
  # for a card as for a password (agent/server.mjs).
  test "a card fetched within the time Rails hands it over for still reaches a sidecar that waits" do
    wait = Rails.root.join("agent/server.mjs").read[/^export const SIGN_IN_WAIT_MS = (\d+);/, 1].to_i.fdiv(1000).seconds
    assert_operator 2 * DurableAssistants::Link::TIMEOUT.seconds, :<, Tool::SignInWithSavedPassword::FETCH_WITHIN
    assert_operator Tool::SignInWithSavedPassword::FETCH_WITHIN, :<, wait
  end

  test "a cancel that lands while the job asks Link is not undone by Link's approval" do
    stub_link("approved")
    invoke
    payment = @conversation.invocations.sole.payment_request
    payment.advance
    PaymentRequest.find(payment.id).cancel!(by: @alice)
    assert_nil payment.advance
    assert payment.reload.canceled?
    assert @conversation.invocations.sole.denied?
  end

  test "a failed charge, or a card left unused, is closed at Link" do
    stub_link("approved", { "status" => "approved", "payment_status_details" => { "outcome" => "failure", "decline_code" => "insufficient_funds" } })
    invoke
    payment = @conversation.invocations.sole.payment_request
    3.times { payment.advance }
    assert payment.reload.failed?
    assert_equal "The charge was declined (insufficient_funds)", payment.failure
    assert_requested :post, "#{API}/spend_requests/lsrq_1/cancel"

    stub_link("approved", "approved", id: "lsrq_2")
    invoke(call_id: "toolu_2")
    unused = PaymentRequest.where.not(id: payment.id).sole
    2.times { unused.advance }
    travel PaymentRequest::CARD_LASTS + 1.minute do
      assert_nil unused.advance
    end
    assert unused.reload.expired?
    assert_requested :post, "#{API}/spend_requests/lsrq_2/cancel"
  end

  test "Link refusing the request fails the call, and its answer's body is never repeated" do
    stub_request(:post, "#{API}/spend_requests").to_return(json({ error: { code: "amount_too_large", message: "Too much" }, card: { number: NUMBER } }, http: 400))
    invoke
    payment = @conversation.invocations.sole.payment_request
    assert_nil payment.advance
    assert payment.reload.failed?
    assert_equal "Link refused the request: Link answered HTTP 400 (amount_too_large): Too much", payment.failure
    assert @conversation.invocations.sole.failed?
    assert_not_includes @conversation.invocations.sole.error, NUMBER
  end

  test "disconnecting the wallet cancels an open payment at Link first" do
    stub_link("pending_approval")
    stub_request(:post, "#{SIGN_IN}/device/revoke").to_return(json({}))
    invoke
    payment = @conversation.invocations.sole.payment_request
    payment.advance
    @alice.disconnect_wallet!
    assert payment.reload.canceled?
    assert_requested :post, "#{API}/spend_requests/lsrq_1/cancel"
    assert_not @alice.reload.wallet_connected?
  end

  test "the job asks again while it waits, a second job for it does nothing, and it stops when it is settled" do
    stub_link("pending_approval")
    invoke
    payment = @conversation.invocations.sole.payment_request
    clear_enqueued_jobs
    PaymentRequestJob.perform_now(payment)
    assert_enqueued_with(job: PaymentRequestJob, args: [ payment ])
    assert_in_delta PaymentRequest::ASK_EVERY.from_now, payment.reload.next_ask_at, 1

    clear_enqueued_jobs
    PaymentRequestJob.perform_now(payment)
    assert_no_enqueued_jobs only: PaymentRequestJob
    assert_requested :get, "#{API}/spend_requests/lsrq_1", times: 0

    travel PaymentRequest::ASK_EVERY + 1.second
    payment.update!(state: :paid)
    PaymentRequestJob.perform_now(payment)
    assert_no_enqueued_jobs only: PaymentRequestJob
    assert_nil payment.reload.next_ask_at
  end

  test "a payment whose job was lost is picked up again, and one whose job is alive is left alone" do
    stub_link("pending_approval")
    invoke
    lost = @conversation.invocations.sole.payment_request
    invoke(call_id: "toolu_2")
    alive = PaymentRequest.where.not(id: lost.id).sole
    alive.update_column(:next_ask_at, 3.seconds.from_now)

    travel PaymentRequest::OVERDUE + 1.minute do
      alive.update_column(:next_ask_at, 3.seconds.from_now)
      clear_enqueued_jobs
      PaymentRequestSweepJob.perform_now
      assert_enqueued_jobs 1, only: PaymentRequestJob
      assert_enqueued_with(job: PaymentRequestJob, args: [ lost ])
    end
  end

  test "an access token about to run out is renewed first" do
    @alice.update!(link_session: @alice.link_session.merge("expires_at" => 10.seconds.from_now.to_i))
    stub_request(:post, "#{SIGN_IN}/device/token").to_return(json(access_token: "access-3", refresh_token: "refresh-3", expires_in: 3600))
    assert_equal "access-3", @alice.wallet_token
    assert_requested(:post, "#{SIGN_IN}/device/token") { it.body.include?("grant_type=refresh_token") && it.body.include?("refresh_token=refresh-1") }
  end

  test "advance reports Link::Error once on give-up or expiry with IDs only, never on retries" do
    post_unavailable = stub_request(:post, "#{API}/spend_requests").to_return(json({ error: { code: "unavailable" } }, http: 503))
    invoke
    payment = @conversation.invocations.sole.payment_request
    reports = capture_error_reports(DurableAssistants::Link::Error) { assert_nil payment.advance }
    remove_request_stub(post_unavailable)
    assert_equal 1, reports.size
    assert reports.sole.handled
    ctx = reports.sole.context.except(:rails, :job)
    assert_equal({ payment_request_id: payment.id, invocation_id: payment.invocation_id, state: "requested" }, ctx)
    [ "2450", "shop.example.com", "app.link.com", "lsrq_" ].each { |sensitive| assert_not_includes ctx.to_json, sensitive }

    stub_link("pending_approval")
    invoke(call_id: "toolu_waiting")
    waiting = @conversation.invocations.find_by!(call_id: "toolu_waiting").payment_request
    waiting.advance
    stub_request(:get, "#{API}/spend_requests/lsrq_1").to_return(json({ error: { code: "unavailable" } }, http: 503))

    retry_reports = capture_error_reports(DurableAssistants::Link::Error) do
      2.times { assert_equal PaymentRequest::WATCH_EVERY, waiting.advance }
    end
    assert_empty retry_reports, "transient advance retries do not report on every retry"

    expiry_reports = travel 31.minutes do
      capture_error_reports(DurableAssistants::Link::Error) { assert_nil waiting.advance }
    end
    assert_equal 1, expiry_reports.size
    assert expiry_reports.sole.handled
    assert waiting.reload.expired?
    ctx = expiry_reports.sole.context.except(:rails, :job)
    assert_equal({ payment_request_id: waiting.id, invocation_id: waiting.invocation_id, state: "expired" }, ctx)
    [ "2450", "shop.example.com", "app.link.com", "lsrq_1" ].each { |sensitive| assert_not_includes ctx.to_json, sensitive }
    assert_empty capture_error_reports(DurableAssistants::Link::Error) { assert_nil waiting.advance }

    stub_link("pending_approval", id: "lsrq_2")
    invoke(call_id: "toolu_double")
    both_fail = @conversation.invocations.find_by!(call_id: "toolu_double").payment_request
    both_fail.advance
    stub_request(:get, "#{API}/spend_requests/lsrq_2").to_return(json({ error: { code: "unavailable" } }, http: 503))
    stub_request(:post, "#{API}/spend_requests/lsrq_2/cancel").to_return(json({ error: { code: "unavailable" } }, http: 503))
    close_fail_reports = travel 31.minutes do
      capture_error_reports(DurableAssistants::Link::Error) { assert_equal PaymentRequest::WATCH_EVERY, both_fail.advance }
    end
    assert_equal 1, close_fail_reports.size, "failed cancel inside close! reports once, not double-reported by advance"
  end

  test "invalid time strings fall back without swallowing unexpected parse errors" do
    approve_card
    payment = @conversation.invocations.sole.payment_request
    kept_until = payment.card_valid_until
    payment.filled!("number" => NUMBER, "valid_until" => "not-a-date")
    assert_equal kept_until.to_i, payment.reload.card_valid_until.to_i

    stub_request(:post, "#{API}/spend_requests").to_return(json(id: "lsrq_bad_time", status: "pending_approval", expires_at: "not-a-date"))
    invoke(call_id: "toolu_bad_time")
    bad_time = @conversation.invocations.find_by!(call_id: "toolu_bad_time").payment_request
    assert_equal PaymentRequest::ASK_EVERY, bad_time.advance
    assert_in_delta DurableAssistants::Link::APPROVE_WITHIN.from_now, bad_time.reload.expires_at, 5

    stub_request(:post, "#{API}/spend_requests").to_return(json(id: "lsrq_int_time", status: "pending_approval", expires_at: 123))
    invoke(call_id: "toolu_int_time")
    int_time = @conversation.invocations.find_by!(call_id: "toolu_int_time").payment_request
    assert_equal PaymentRequest::ASK_EVERY, int_time.advance
    assert_in_delta DurableAssistants::Link::APPROVE_WITHIN.from_now, int_time.reload.expires_at, 5

    orig_zone = Time.method(:zone)
    broken_zone = orig_zone.call.dup
    broken_zone.define_singleton_method(:parse) { |*| raise RuntimeError, "unexpected time parse bug" }
    Time.define_singleton_method(:zone) { broken_zone }
    begin
      assert_raises(RuntimeError) { payment.filled!("number" => NUMBER, "valid_until" => "2030-01-01T00:00:00Z") }

      stub_request(:post, "#{API}/spend_requests").to_return(json(id: "lsrq_boom_time", status: "pending_approval", expires_at: "2030-01-01T00:00:00Z"))
      invoke(call_id: "toolu_boom_time")
      boom = @conversation.invocations.find_by!(call_id: "toolu_boom_time").payment_request
      assert_raises(RuntimeError) { boom.advance }
    ensure
      Time.define_singleton_method(:zone, orig_zone)
    end

    payment.filled!("number" => NUMBER, "valid_until" => 123)
    assert_equal kept_until.to_i, payment.reload.card_valid_until.to_i
  end

  private
    def sign_in_as(user) = sign_in_via_ajent(subject: user.oidc_sub, email: "operator@example.com", name: user.name)

    def invoke(call_id: "toolu_1")
      post "/agent/invocations", params: invocation_payload(@conversation, tool: "pay_by_card", arguments: ARGUMENTS, call_id: call_id),
        headers: rails_bearer, as: :json
      response.parsed_body
    end

    def redeem(call_id: "toolu_1")
      invocation_payload(@conversation, tool: "pay_by_card", arguments: ARGUMENTS, call_id: call_id).slice(:actorId, :workspaceId, :conversationId, :taskId, :callId)
    end

    def approve_card
      stub_link("approved")
      invoke
      2.times { @conversation.invocations.sole.payment_request.advance }
      invoke
      perform_enqueued_jobs(only: InvocationCallJob)
      assert_equal "done", invoke["status"]
    end

    # Runs before each fetch from Link, standing in for what happens while it
    # is slow to answer.
    def while_fetching(meanwhile)
      fetch = DurableAssistants::Link.method(:card)
      DurableAssistants::Link.define_singleton_method(:card) { |*arguments| meanwhile.call.then { fetch.call(*arguments) } }
      yield
    ensure
      DurableAssistants::Link.define_singleton_method(:card, fetch)
    end

    def json(body = nil, http: 200, **fields) = { status: http, body: (body || fields).to_json, headers: { "Content-Type" => "application/json" } }

    # Link's request (lsrq_1 for the first made, and so on), answering each
    # look with the next status or whole answer, the last one from then on.
    def stub_link(*answers, id: "lsrq_1")
      looks = answers.map { it.is_a?(Hash) ? it : { "status" => it } }
        .map { json({ id: id, card_brand: "visa", card_last4: "4242" }.merge(it)) }
      stub_request(:get, "#{API}/spend_requests/#{id}").to_return(*looks) if looks.any?
      stub_request(:get, "#{API}/spend_requests/#{id}?include=card").to_return(json(id: id, status: "approved",
        card: { id: "card_1", brand: "visa", number: NUMBER, cvc: CVC, exp_month: 12, exp_year: 2030,
          billing_address: { name: "Alice Example", postal_code: "94110", country: "US", line1: "1 Example St" } }))
      stub_request(:post, "#{API}/spend_requests/#{id}/cancel").to_return(json(id: id, status: "canceled"))
    end

    def capture_log
      output = StringIO.new
      logger = ActiveSupport::Logger.new(output)
      Rails.logger.broadcast_to(logger)
      yield
      output.string
    ensure
      Rails.logger.stop_broadcasting_to(logger)
    end
end
