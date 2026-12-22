require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# A one-time link to a conversation's screen, for someone who isn't signed in
# here: a person types a code into the agent's browser from their own phone.
# The link opens on one device only, for ten minutes, until its owner ends it
# or the visitor says they're done, and reaches that screen and nothing else.
class ScreenPassesTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  UPGRADE = { "Upgrade" => "websocket", "Connection" => "Upgrade", "Sec-WebSocket-Version" => "13",
              "Sec-WebSocket-Key" => Base64.strict_encode64("the sample nonce"), "Origin" => "http://localhost" }.freeze # RFC 6455's

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @owner = User.find_by!(oidc_sub: "42") # tenancy-ok: test reads the person it signed in
    @agent = @owner.agents.sole
    @agent.create_computer!(provider: "sprites", state: "on")
    @conversation = create_conversation(@agent)
    @reached = []
    @original = Conversation.instance_method(:screen)
    reached, computer = @reached, Class.new { def read = nil; def write(*) = nil; def flush = nil }.new
    Conversation.define_method(:screen) { |&block| reached << id; block.call(computer) }
  end

  teardown do
    Conversation.define_method(:screen, @original)
    remove_sidecar_settings
  end

  test "the owner makes a link on the screen page, shown once, and the screen page offers it" do
    get conversation_screen_path(@conversation)
    assert_select "form[action='#{conversation_screen_passes_path(@conversation)}'] button", text: "Share this screen"

    link = share
    assert_match %r{\Ahttp://[^/]+/screen_passes/[A-Za-z0-9]{32,}\z}, link
    pass = @conversation.screen_passes.sole
    assert_equal @owner, pass.created_by
    assert_in_delta 10.minutes.from_now, pass.expires_at, 5
    assert_not_includes pass.attributes.to_json, link.split("/").last, "only its digest is kept"

    get conversation_screen_path(@conversation)
    assert_not_includes response.body, link, "the link is never shown again"
    assert_select ".screen-share", text: /open until/
  end

  test "the owner's screen page says when a link closes in the agent's zone, named in words" do
    @agent.update!(time_zone: "Eastern Time (US & Canada)")
    travel_to Time.utc(2026, 12, 8, 12, 50) do
      share
      get conversation_screen_path(@conversation)
      assert_select ".screen-share", text: /A link is open until 8 am Eastern time\. It hasn’t been opened yet\./
      assert_select ".screen-share", text: /\bE[SD]?T\b/, count: 0
    end

    @conversation.screen_passes.delete_all
    travel_to Time.utc(2026, 12, 8, 2, 0) do
      link = share
      as_visitor { open_link link }
      get conversation_screen_path(@conversation)
      assert_select ".screen-share", text: /A link is open until 9:10 pm Eastern time\. It was opened on a device\./
    end
  end

  test "the visitor's screen page says when the link closes in the agent's zone, named in words" do
    @agent.update!(time_zone: "Eastern Time (US & Canada)")
    travel_to Time.utc(2026, 12, 8, 12, 50) do
      link = share
      as_visitor do
        open_link link
        assert_select ".screen-share--visitor p", text: "#{@owner.name} shared this screen with you until 8 am Eastern time. Tap Keyboard, then type into the field on the screen. Press Done when you’ve finished."
        assert_select ".screen-share--visitor", text: /\bE[SD]?T\b/, count: 0
      end
    end

    @conversation.screen_passes.delete_all
    travel_to Time.utc(2026, 12, 8, 2, 0) do
      link = share
      as_visitor do
        open_link link
        assert_select ".screen-share--visitor p", text: "#{@owner.name} shared this screen with you until 9:10 pm Eastern time. Tap Keyboard, then type into the field on the screen. Press Done when you’ve finished."
      end
    end
  end

  test "opened without a sign-in it shows the screen and relays only to that conversation's computer" do
    link = share
    as_visitor do
      open_link link
      assert_response :success
      assert_select "[data-controller=screen] [data-screen-target=display]"
      assert_select "form[action='#{URI(link).path}'] button", text: "Done"

      get link, headers: UPGRADE
      assert_equal [ @conversation.id ], @reached

      get conversation_path(@conversation)
      assert_redirected_to sign_in_path, "the link reaches the screen and nothing else"
      get conversation_screen_path(@conversation), headers: UPGRADE
      assert_redirected_to sign_in_path
    end
  end

  # A link in a text is fetched by link previews before the person taps it:
  # a GET shows the agent's screen's name and a button, and claims nothing.
  test "opening the link claims nothing until its button is pressed, so a link preview can't take it" do
    link = share
    as_visitor do
      get link
      assert_response :success
      assert_select "title", "Assistant's screen · #{DurableAssistants.config(:app, :name)}"
      assert_select "h1", "See Assistant’s screen live"
      assert_select "p", "It opens on this device only, for 10 minutes."
      assert_select "form[action='#{URI(link).path}'][method=post] button", text: "Open Assistant's screen"
      assert_select "[data-controller=screen]", count: 0
      assert_nil @conversation.screen_passes.sole.opened_at
      assert_empty cookies.to_hash.keys.grep(/\Ascreen_pass_/), "no device key yet"
      get link, headers: UPGRADE
      assert_response :not_found
    end
    as_visitor do
      open_link link
      assert_select "[data-controller=screen] [data-screen-target=display]"
      assert @conversation.screen_passes.sole.opened_at
      post URI(link).path
      assert_redirected_to URI(link).path, "the device that holds it is the same device"
    end
    assert_empty @reached
  end

  # As production checks forgery: a browser names the site a form was sent
  # from, and only the site's own page may press the button.
  test "the button's claim goes through forgery protection: a POST from anywhere but the link's page claims nothing" do
    link = share
    as_visitor do
      with_forgery_protection do
        post URI(link).path, headers: { "Sec-Fetch-Site" => "cross-site", "Origin" => "https://evil.example" }
        assert_response :unprocessable_content
        post URI(link).path, headers: { "Origin" => "null" }
        assert_response :unprocessable_content
        assert_nil @conversation.screen_passes.sole.opened_at

        post URI(link).path, headers: { "Sec-Fetch-Site" => "same-origin", "Origin" => "http://www.example.com" }
        assert_redirected_to URI(link).path, "the link's own page may press it"
        assert @conversation.screen_passes.sole.opened_at
      end
    end
  end

  test "it opens on one device only: the same phone may reload, another is refused, before and after" do
    link = share
    as_visitor do
      open_link link
      get link
      assert_response :success
    end
    as_visitor do
      post URI(link).path
      assert_response :gone
      assert_link_elsewhere
      get link
      assert_response :gone
      assert_link_elsewhere
      get link, headers: UPGRADE
      assert_response :not_found
    end
    assert_equal 0, @reached.size
  end

  # Its page answers 200, so a carrier's reviewer who opens a filed sample link sees a page, not an error
  # its websocket and button are still refused.
  test "after ten minutes it is over: the page says the link has ended, and its websocket and button are refused" do
    link = share
    as_visitor do
      open_link link
      travel 10.minutes + 1.second
      get link
      assert_response :success
      assert_link_over
      get link, headers: UPGRADE
      assert_response :not_found
    end
    as_visitor do
      get link
      assert_response :success
      assert_link_over
      head link
      assert_response :success, "a link checker's HEAD, as its GET"
      post URI(link).path
      assert_response :gone
      assert_link_over
    end
    assert_empty @reached
  end

  test "ended by its owner, or by the visitor's Done, it opens no more" do
    first = share
    as_visitor { open_link first }
    delete conversation_screen_pass_path(@conversation, @conversation.screen_passes.sole)
    assert_redirected_to conversation_screen_path(@conversation)
    as_visitor do
      get first
      assert_response :success
      assert_link_over
      head first
      assert_response :success, "a link checker's HEAD, as its GET"
    end

    second = share
    as_visitor do
      open_link second
      delete URI(second).path
      assert_response :success
      assert_match "Thanks", response.body
      get second
      assert_response :success
      assert_link_over
      get second, headers: UPGRADE
      assert_response :not_found
    end
    assert_empty @reached
  end

  # As production checks forgery. A browser posts a form with Origin "null"
  # from a page sent with Referrer-Policy no-referrer, which Rails refuses:
  # the visitor's Done would fail. same-origin still sends the link's address
  # to no other site.
  test "Done goes through with forgery protection on, from a page whose policy lets the browser name its origin" do
    link = share
    as_visitor do
      with_forgery_protection do
        get link
        post URI(link).path, headers: { "Sec-Fetch-Site" => "same-origin", "Origin" => "http://www.example.com" }
        follow_redirect!
        assert_equal "same-origin", response.headers["Referrer-Policy"]
        # What one sends under no-referrer, refused, as the browser pass found.
        delete URI(link).path, headers: { "Origin" => "null" }
        assert_response :unprocessable_content
        # What a browser sends from that page: its own site, by name.
        delete URI(link).path, headers: { "Sec-Fetch-Site" => "same-origin", "Origin" => "http://www.example.com" }
        assert_response :success
        assert_match "Thanks", response.body
      end
    end
  end

  test "a websocket needs the device that opened it and the site's own Origin" do
    link = share
    as_visitor do
      get link, headers: UPGRADE
      assert_response :not_found, "no page opened on this device first"
    end
    as_visitor do
      open_link link
      get link, headers: UPGRADE.merge("Origin" => "https://evil.example")
      assert_response :forbidden
    end
    assert_empty @reached
  end

  # As an ended link's page: the filed sample link is one no pass has (Telnyx::CampaignPayload::SAMPLE_TOKEN).
  # Its websocket, button and Done are still not found.
  test "an unknown or malformed link's page says the link has ended, the rest is not found, and the address is limited to 30 a minute" do
    as_visitor do
      [ "x" * 40, "nope" ].each do |token|
        get "/screen_passes/#{token}"
        assert_response :success
        assert_link_over
        assert_not_includes response.body, token
      end
      head "/screen_passes/#{"x" * 40}"
      assert_response :success, "a link checker's HEAD, as its GET"
      get "/screen_passes/#{"x" * 40}", headers: UPGRADE
      assert_response :not_found
      post "/screen_passes/#{"x" * 40}"
      assert_response :not_found
      delete "/screen_passes/#{"x" * 40}"
      assert_response :not_found
      24.times { get "/screen_passes/nope" }
      get "/screen_passes/nope"
      assert_response :too_many_requests
    end
  end

  test "an expired link and an unknown one get the same page, in the approved words, with the install's name and support address" do
    link = share
    with_setting(:app, :name, "Acorn") do
      with_setting(:app, :support_address, "support@acn.test") do
        travel 10.minutes + 1.second do
          [ link, "/screen_passes/#{"x" * 40}" ].each do |address|
            as_visitor do
              get address
              assert_response :success
              assert_select "title", "This screen link has ended · Acorn"
              assert_select "h1", "This screen link has ended"
              assert_select ".screen-share--visitor p", "Screen links from an Acorn assistant work for 10 minutes. Ask the assistant for a new one. Help: support@acn.test"
            end
          end
        end
      end
    end
  end

  test "the ended page's 10 minutes is how long a link lasts" do
    as_visitor do
      get "/screen_passes/nope"
      assert_select "p", /work for #{Regexp.escape(ScreenPass::LASTS.inspect)}\./
      assert_equal "10 minutes", ScreenPass::LASTS.inspect
    end
  end

  test "a live link from another device is unchanged by the ended page: its button, then its screen" do
    link = share
    as_visitor do
      get link
      assert_response :success
      assert_select "h1", "See Assistant’s screen live"
      assert_select "h1", { text: "This screen link has ended", count: 0 }
      post URI(link).path
      assert_redirected_to URI(link).path
      follow_redirect!
      assert_response :success
      assert_select "[data-controller=screen] [data-screen-target=display]"
      get link, headers: UPGRADE
      assert_equal [ @conversation.id ], @reached
    end
  end

  test "only a conversation of the person's workspace with a screen can be shared" do
    theirs = create_user(name: "Mallory").agents.sole
    theirs.create_computer!(provider: "sprites", state: "on")
    other = create_conversation(theirs, durable_id: "m")
    post conversation_screen_passes_path(other)
    assert_response :not_found

    @agent.computer.update!(state: "off")
    post conversation_screen_passes_path(@conversation)
    assert_response :not_found
    assert_equal 0, ScreenPass.count # tenancy-ok: counts every pass the test made
  end

  test "while an operator holds the computer the visitor's websocket is refused before the sidecar is asked" do
    link = share
    as_visitor do
      open_link link
      @agent.computer.hold!
      get link, headers: UPGRADE
      assert_response :service_unavailable
    end
    assert_empty @reached
  end

  private
    # The link, as the owner's page shows it once.
    def share
      post conversation_screen_passes_path(@conversation), as: :turbo_stream
      assert_response :success
      response.body[%r{name="screen_link" value="([^"]+)"}, 1]
    end

    def with_forgery_protection
      was, ActionController::Base.allow_forgery_protection = ActionController::Base.allow_forgery_protection, true
      yield
    ensure
      ActionController::Base.allow_forgery_protection = was
    end

    # Another browser: no session of the owner's, its own cookies.
    # The visitor opens the link and presses its button, as a person does.
    def open_link(link)
      get link
      post URI(link).path
      follow_redirect!
    end

    # Every way a link is over, or never was, reads the same, and offers a visitor nothing: no name, no
    # screen, no button.
    def assert_link_over
      assert_select "title", "This screen link has ended · #{DurableAssistants.config(:app, :name)}"
      assert_select "h1", "This screen link has ended"
      assert_select "p", /\AScreen links from an? #{Regexp.escape(DurableAssistants.config(:app, :name))} assistant work for 10 minutes\. Ask the assistant for a new one\. Help: #{Regexp.escape(DurableAssistants.config(:app, :support_address))}\z/
      assert_select "[data-controller=screen], form, button", count: 0
      assert_select "a", { text: /Message/, count: 0 }, "a visitor is offered nothing"
      [ @agent.name, @owner.name, @conversation.title ].compact_blank.each { assert_no_match(/\b#{Regexp.escape(it)}\b/, response.body) }
    end

    # A link another device opened: refused, as it was.
    def assert_link_elsewhere
      assert_select "title", "Link expired · #{DurableAssistants.config(:app, :name)}"
      assert_select "h1", "This link no longer works."
      assert_select "p", "Each link works for 10 minutes, on the first device that opens it. Ask #{@agent.name} for a new one."
      assert_select "a", { text: /Message/, count: 0 }, "a visitor is offered nothing"
    end

    def as_visitor
      saved = cookies.to_hash
      reset!
      yield
    ensure
      reset!
      saved.each { |name, value| cookies[name] = value }
    end
end
