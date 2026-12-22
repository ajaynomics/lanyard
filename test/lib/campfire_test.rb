require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# The install makes, points and removes an agent's Campfire bot through stock
# ONCE Campfire's own pages. campfire_v1_5_8/ holds those pages as v1.5.8
# served them, recorded from the pinned image, so this fails when they no
# longer match; a page that has changed sends the person to set the bot up by
# hand, never a guess.
class CampfireTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include ActiveJob::TestHelper

  CAMPFIRE = "http://example-campfire".freeze
  RECORDED = Rails.root.join("test/lib/campfire_v1_5_8")
  # The made-up bots in the recorded bots page, by Campfire number.
  BOT_2 = "2-SynthBotKey1".freeze
  BOT_3 = "3-SynthBotKey2".freeze
  SIGNED_IN = { "Set-Cookie" => "session_token=signed%3D%3D--abc; path=/; httponly; samesite=lax" }.freeze

  setup do
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: test reads the person it signed in
    name_agent(@agent, "Iris")
  end

  test "with no Campfire address set, the administrator signs in to the office's own Campfire, as the bots post to it" do
    with_setting(:campfire, :url, nil) do
      with_setting(:campfire, :admin_email, "admin@example.com") do
        with_setting(:campfire, :admin_password, "correct-horse") do
          assert_not DurableAssistants::Campfire.admin?, "outside Kamal there is no office"
          with_kamal(container: "acme-web-7b474d4", version: "7b474d4") do
            assert DurableAssistants::Campfire.admin?
            assert_equal "http://acme-campfire", DurableAssistants::Campfire.url
            assert_equal DurableAssistants::Campfire.url, CampfireBot.url
            stub_request(:get, "http://acme-campfire/session/new").to_return(status: 503)
            assert_raises(DurableAssistants::Campfire::Error) { DurableAssistants::Campfire.admin.create_bot(name: "Iris", webhook_url: "http://acme-web/x") }
            assert_requested :get, "http://acme-campfire/session/new"
          end
        end
      end
    end
  end

  test "Make a bot signs in as the administrator, makes the bot named for the agent and pointed at its webhook, and keeps its key" do
    stub_campfire
    with_admin do
      get agent_channels_path(@agent)
      assert_select "button", text: "Make Iris a bot"
      post agent_campfire_bot_path(@agent)
    end

    bot = @agent.reload.campfire_bot
    assert_equal BOT_2, bot.bot_key
    assert_match(/Only the coordinator deletes rooms/, @agent.skills.find_by!(name: "campfire-rooms").body, "how rooms are used comes with the bot")
    assert_redirected_to agent_channels_path(@agent)
    assert_equal "Iris is a Campfire bot, in every open room.", flash[:notice]

    assert_requested :post, "#{CAMPFIRE}/session", body: { "email_address" => "admin@example.com", "password" => "correct-horse" }
    assert_requested(:post, "#{CAMPFIRE}/account/bots") { |request|
      form = Rack::Utils.parse_query(request.body)
      form["user[name]"] == "Iris" && form["user[webhook_url]"] == bot.webhook_url && request.headers["Cookie"].include?("session_token=") &&
        request.headers["Sec-Fetch-Site"] == "same-origin"
    }
  end

  test "a new agent is made a bot as it is made; when Campfire has changed, the agent is still made and its Channels page offers the bot" do
    stub_campfire(named: "Juno")
    with_admin do
      perform_enqueued_jobs(only: CampfireBotJob) do
        post agents_path, params: { agent: { name: "Juno", purpose: "Plans the trips." } }
      end
    end
    assert_equal BOT_2, Agent.find_by!(name: "Juno").campfire_bot.bot_key # tenancy-ok: the test's own agent

    stub_campfire(bots_new: "<form method='post' action='/account/bots'></form>")
    with_admin do
      perform_enqueued_jobs(only: CampfireBotJob) do
        post agents_path, params: { agent: { name: "Kit", purpose: "Plans the trips." } }
      end
      kit = Agent.find_by!(name: "Kit") # tenancy-ok: the test's own agent
      assert_nil kit.campfire_bot
      get agent_channels_path(kit)
      assert_select "p", text: /Kit has no Campfire bot yet/
      assert_select "button", text: "Make Kit a bot"
    end
  end

  test "a new webhook address is given to Campfire, and removing the bot deactivates it there" do
    stub_campfire
    bot = @agent.create_campfire_bot!(bot_key: BOT_2)
    with_admin do
      post agent_campfire_bot_token_path(@agent)
      assert_equal "New webhook address, and Campfire has it.", flash[:notice]
      assert_requested(:post, "#{CAMPFIRE}/account/bots/2") { |request|
        form = Rack::Utils.parse_query(request.body)
        form["_method"] == "patch" && form["user[webhook_url]"] == bot.reload.webhook_url
      }

      perform_enqueued_jobs(only: CampfireBotRemovalJob) { delete agent_campfire_bot_path(@agent) }
    end

    assert_nil @agent.reload.campfire_bot
    assert_requested(:post, "#{CAMPFIRE}/account/bots/2") { Rack::Utils.parse_query(it.body)["_method"] == "delete" }
  end

  test "deleting the agent deactivates its bot" do
    stub_campfire
    @agent.create_campfire_bot!(bot_key: BOT_2)
    with_admin { perform_enqueued_jobs(only: CampfireBotRemovalJob) { @agent.destroy! } }

    assert_requested(:post, "#{CAMPFIRE}/account/bots/2") { Rack::Utils.parse_query(it.body)["_method"] == "delete" }
  end

  test "a pasted key Campfire doesn't list can't steer another person's bot: no new webhook, no rooms, and deleting it removes nothing there" do
    stub_campfire
    stub_rooms
    bot = @agent.create_campfire_bot!(bot_key: "7-NotTheRealKey")
    with_admin do
      report = assert_error_reported(RuntimeError) { post agent_campfire_bot_token_path(@agent) }
      assert report.handled
      assert_includes report.error.message, "DurableAssistants::Campfire::Error"
      assert_equal @agent.id, report.context[:agent_id]
      assert_not_includes report.inspect, "7-NotTheRealKey"
      assert_match "doesn't show this bot's key", flash[:alert]
      assert_match "doesn't show this bot's key", call_tool("campfire_rooms", {}, call_id: "c1")[:result][:error]
      assert_match "doesn't show this bot's key", call_tool("campfire_make_room", { name: "Lisbon trip" }, call_id: "c2")[:result][:error]
      perform_enqueued_jobs(only: CampfireBotRemovalJob) { delete agent_campfire_bot_path(@agent) }
    end

    assert_not CampfireBot.exists?(bot.id) # tenancy-ok: proves it is gone here
    assert_not_requested :post, %r{/account/bots/7}
    assert_not_requested :post, "#{CAMPFIRE}/rooms/closeds"
  end

  test "a key Campfire lists is vouched for once, a bot made here needs no check, and a key pasted again is checked again" do
    stub_campfire
    bot = @agent.create_campfire_bot!(bot_key: BOT_2)
    with_admin do
      assert_equal 2, bot.confirmed_campfire_id
      assert bot.reload.confirmed_at
      assert_equal 2, bot.confirmed_campfire_id
      assert_requested :get, "#{CAMPFIRE}/account/bots", times: 1

      bot.update!(bot_key: "7-NotTheRealKey")
      assert_nil bot.confirmed_at
      assert_raises(DurableAssistants::Campfire::Error) { bot.confirmed_campfire_id }

      bot.destroy!
      made = CampfireBot.make_for(@agent.reload)
      assert made.confirmed_at
    end
  end

  test "Campfire vouches for a key only when a post command shows exactly that key, not one inside another or with another number in front" do
    stub_campfire
    with_admin do
      admin = DurableAssistants::Campfire.admin
      assert admin.lists_key?(BOT_2)
      assert_not admin.lists_key?("1/#{BOT_2}"), "bot 2's own key behind room 1 would act on bot 1"
      assert_not admin.lists_key?(BOT_2.sub(/\A2-/, "3-")), "bot 2's token with another number in front"
      assert_not admin.lists_key?(BOT_2.chop)
    end
    assert_not @agent.build_campfire_bot(bot_key: "1/#{BOT_2}").valid?
    assert_not @agent.build_campfire_bot(bot_key: "0#{BOT_2}").valid?
  end

  test "a changed form sends the person to set the bot up by hand, and makes nothing" do
    stub_campfire(bots_new: "<form method='post' action='/account/bots'><input name='user[title]'></form>")
    report = assert_error_reported(RuntimeError) { with_admin { post agent_campfire_bot_path(@agent) } }

    assert report.handled
    assert_includes report.error.message, "DurableAssistants::Campfire::Changed"
    assert_equal @agent.id, report.context[:agent_id]
    assert_not_includes report.inspect, "correct-horse"
    assert_nil @agent.reload.campfire_bot
    assert_equal "Campfire's new bot form isn't as v1.5.8 had it, so this can't be done from here. Do it by hand in Campfire.", flash[:alert]
    assert_not_requested :post, "#{CAMPFIRE}/account/bots"
  end

  test "a wrong password says so" do
    stub_campfire
    stub_request(:post, "#{CAMPFIRE}/session").to_return(status: 401, body: recorded("session-new"))
    report = assert_error_reported(RuntimeError) { with_admin { post agent_campfire_bot_path(@agent) } }

    assert report.handled
    assert_includes report.error.message, "DurableAssistants::Campfire::Error"
    assert_equal @agent.id, report.context[:agent_id]
    assert_not_includes report.inspect, "correct-horse"
    assert_equal "Campfire refused the administrator's email and password.", flash[:alert]
    assert_nil @agent.reload.campfire_bot
  end

  test "without an administrator the key is pasted, and nothing is asked of Campfire" do
    with_setting(:campfire, :url, CAMPFIRE) do
      get agent_channels_path(@agent)
      assert_select "button", text: "Make Iris a bot", count: 0
      assert_select "input[name='campfire_bot[bot_key]']"

      @agent.create_campfire_bot!(bot_key: BOT_2)
      perform_enqueued_jobs { delete agent_campfire_bot_path(@agent) }
    end
    assert_not_requested :any, /example-campfire/
  end

  test "campfire_rooms lists the rooms the bot is in by number and name, from the bots page, and which have written to it" do
    stub_campfire
    conversation = create_conversation(@agent)
    bot = @agent.create_campfire_bot!(bot_key: BOT_2)
    bot.hear(3, "Trips")
    bot.hear(5, "Left") # wrote to it once; Campfire no longer has it there
    rooms = ->(call_id) {
      payload = invocation_payload(conversation, tool: "campfire_rooms", arguments: {}, call_id: call_id)
      receive = -> { Invocation.receive(conversation, task_id: payload[:taskId], call_id: call_id, tool: "campfire_rooms", arguments: {}, digest: payload[:digest]) }
      receive.()
      perform_enqueued_jobs(only: InvocationCallJob)
      receive.().deep_symbolize_keys
    }

    with_admin do
      assert_includes conversation.reload.definition.fetch(:lookup).pluck(:name), "campfire_rooms"
      stub_request(:get, "#{CAMPFIRE}/account/bots").to_return(body: recorded("bots-index-two"), headers: { "Content-Type" => "text/html" })
      assert_equal [ { room: 1, name: "All Talk", wrote_to_you: false }, { room: 3, name: "Lisbon trip", wrote_to_you: true } ], rooms.("c1")[:result][:rooms],
        "Campfire's names, and only the rooms Campfire has it in"
    end
    assert_requested :post, "#{CAMPFIRE}/session", body: hash_including("email_address" => "admin@example.com"), times: 1 # one session, vouching for the key and listing
    assert_not_requested :post, "#{CAMPFIRE}/session", body: hash_including("_method" => "delete")

    with_setting(:campfire, :url, CAMPFIRE) do
      listed = rooms.("c2")[:result]
      assert_equal [ { room: 3, name: "Trips", wrote_to_you: true }, { room: 5, name: "Left", wrote_to_you: true } ], listed[:rooms]
      assert_match(/Only the rooms that have written to you/, listed[:note])
    end
  end

  # A live case: one agent named another in a closed room the other's bot was
  # not in. The relay told it to answer there and marked the room heard, so
  # campfire_rooms listed it and campfire_say posted unasked, to a bare 404.
  # In the recorded bots page Robin's bot (3) is in room 1 only; room 3 is closed.
  test "an agent named in a closed room its bot isn't in is told so, isn't offered the room, and a refused post says why" do
    install_sidecar_settings
    stub_campfire
    stub_request(:get, "#{CAMPFIRE}/account/bots").to_return(body: recorded("bots-index-two"), headers: { "Content-Type" => "text/html" })
    @conversation = create_conversation(@agent)
    iris = @agent.create_campfire_bot!(bot_key: BOT_2)
    iris.hear(3, "Trips")
    robin = name_agent(@agent.user.start_agent("Robin"), "Robin")
    robin.conversation.update!(durable_id: "13", request_id: "r-13")
    robin_bot = robin.create_campfire_bot!(bot_key: BOT_3)
    to_robin = []
    stub_request(:post, "#{SIDECAR}/v1/conversations/13/submissions").to_return { |request|
      to_robin << JSON.parse(request.body)
      { status: 202, body: { id: 1, status: "queued" }.to_json } }
    stub_request(:post, "#{CAMPFIRE}/rooms/3/#{BOT_2}/messages").to_return(status: 201)

    with_admin do
      said = call_tool("campfire_say", { room: 3, text: "@Robin can you check?" })
      assert_equal [ "Robin" ], said.dig(:result, :passed_on), said.inspect
      told = to_robin.sole["content"]
      assert_match "Your bot isn't in Trips (Campfire room 3), so you can't post there", told
      assert_no_match "use campfire_say with room 3", told
      assert_not robin_bot.reload.heard_in?(3), "not a room it may answer in unasked"

      robin_bot.hear(3, "Trips") # as an earlier release's relay left it
      @conversation = robin.conversation.reload
      listed = call_tool("campfire_rooms", {}, call_id: "r1")
      assert_equal [ 1 ], listed.dig(:result, :rooms)&.pluck(:room), "Campfire says it isn't in room 3: #{listed.inspect}"
    end

    with_setting(:campfire, :url, CAMPFIRE) do
      assert_match(/whether your bot is still in them is not known/, call_tool("campfire_rooms", {}, call_id: "r2")[:result][:note])
      refused = stub_request(:post, "#{CAMPFIRE}/rooms/3/#{BOT_3}/messages").to_return(status: 404)
      error = call_tool("campfire_say", { room: 3, text: "On it." }, call_id: "s1")[:result][:error]
      assert_requested refused
      assert_equal "Your bot isn't a member of Campfire room 3, a closed room, so it can't post there. " \
        "Ask the person who runs Campfire to add it, or answer another way.", error
      assert_not robin_bot.reload.heard_in?(3), "a refused room is forgotten, so the next post there asks first"
      stub_request(:post, "#{CAMPFIRE}/rooms/4/#{BOT_3}/messages").to_return(status: 500)
      robin_bot.hear(4, "Other")
      assert_equal "Campfire refused the message (500).", call_tool("campfire_say", { room: 4, text: "On it." }, call_id: "s2")[:result][:error]
    end
  ensure
    remove_sidecar_settings
  end

  test "campfire_make_room makes a closed room with the workspace's people, the agent and the agents it names, and both may post there unasked" do
    stub_campfire
    stub_rooms
    @agent.user.update!(name: "Sam")
    robin = @agent.user.personal_workspace.agents.create!(Agent.starter(:assistant).merge(user: @agent.user, name: "Robin", email_name: "robin"))
    robin_bot = robin.create_campfire_bot!(bot_key: BOT_3)
    bot = @agent.create_campfire_bot!(bot_key: BOT_2)

    with_admin do
      assert_includes @agent.reload.own_tools.map(&:tool_name), "campfire_make_room"
      result = call_tool("campfire_make_room", { name: "Lisbon trip", agents: [ "Robin" ] })[:result]
      assert_equal({ room: 3, name: "Lisbon trip", agents: [ "Iris", "Robin" ], people: [ "Sam" ] }, result)
    end

    assert_requested(:post, "#{CAMPFIRE}/rooms/closeds") { |request|
      form = Rack::Utils.parse_nested_query(request.body)
      form["room"] == { "name" => "Lisbon trip" } && form["user_ids"].sort == %w[ 1 2 3 4 ]
    }
    assert bot.reload.heard_in?(3)
    assert robin_bot.reload.heard_in?(3)
  end

  test "a room an agent makes alone leaves the other bots out, and naming no such agent makes nothing" do
    stub_campfire
    stub_rooms
    @agent.create_campfire_bot!(bot_key: BOT_2)

    with_admin do
      call_tool("campfire_make_room", { name: "Lisbon trip" }, call_id: "c1")
      refused = call_tool("campfire_make_room", { name: "Rome", agents: [ "Nobody" ] }, call_id: "c2")
      assert_equal "No agent here is named Nobody.", refused[:result][:error]
    end

    assert_requested(:post, "#{CAMPFIRE}/rooms/closeds", times: 1) { |request|
      Rack::Utils.parse_nested_query(request.body)["user_ids"].sort == %w[ 1 2 ] # the administrator and Iris; not Robin's bot, nor Sam, no one of the workspace
    }
  end

  # Campfire by workspace (docs/design/workspaces.md, 2.1). The recorded form
  # lists the administrator Maya (1), the bots Iris (2) and Robin (3), and Sam (4).
  test "campfire_make_room brings in the workspace's people by their names in Campfire, not everyone, and no agent of another workspace" do
    stub_campfire
    stub_rooms
    @agent.create_campfire_bot!(bot_key: BOT_2)
    pilot = Workspace.create!(name: "Pilot").tap { it.memberships.create!(user: @agent.user, role: "owner") }
    pilot.agents.create!(Agent.starter(:assistant).merge(user: @agent.user, name: "Robin", email_name: "robin")).create_campfire_bot!(bot_key: BOT_3)

    with_admin do
      refused = call_tool("campfire_make_room", { name: "Rome", agents: [ "Robin" ] }, call_id: "c1")
      assert_equal "No agent here is named Robin.", refused[:result][:error], "the person's agent in another workspace is not here"
      made = call_tool("campfire_make_room", { name: "Lisbon trip" }, call_id: "c2")[:result]
      assert_equal({ room: 3, name: "Lisbon trip", agents: [ "Iris" ], people: [], left_out: [ "Test Operator" ] }, made)

      @agent.user.update!(name: "Sam")
      made = call_tool("campfire_make_room", { name: "Porto" }, call_id: "c3")[:result]
      assert_equal({ room: 3, name: "Porto", agents: [ "Iris" ], people: [ "Sam" ] }, made)
    end

    rooms = WebMock::RequestRegistry.instance.requested_signatures.hash.keys
      .select { it.method == :post && it.uri.path == "/rooms/closeds" }.map { Rack::Utils.parse_nested_query(it.body)["user_ids"].sort }
    assert_equal [ %w[ 1 2 ], %w[ 1 2 4 ] ], rooms, "the administrator and Iris; then Sam, a person of the workspace; never Robin's bot"
  end

  test "campfire_delete_room is the coordinator's alone: off until switched on, it deletes a closed room and every bot forgets it" do
    stub_campfire
    stub_rooms
    bot = @agent.create_campfire_bot!(bot_key: BOT_2)
    bot.hear(3, "Lisbon trip")

    with_admin do
      assert_not_includes @agent.reload.tools([]).map(&:tool_name), "campfire_delete_room"
      @agent.update!(tool_names: @agent.tool_names + [ "campfire_delete_room" ])
      assert_equal({ deleted: true, room: 3 }, call_tool("campfire_delete_room", { room: 3 })[:result])
    end

    assert_requested :post, "#{CAMPFIRE}/rooms/3", body: hash_including("_method" => "delete")
    assert_not bot.reload.heard_in?(3)
  end

  test "campfire_delete_room makes only its own workspace's bots forget the room: room 3 elsewhere may be another Campfire's" do
    stub_campfire
    stub_rooms
    @agent.create_campfire_bot!(bot_key: BOT_2)
    team = Workspace.create!(name: "Team", campfire_url: "https://chat.example.com").tap { it.memberships.create!(user: @agent.user, role: "owner") }
    elsewhere = @agent.user.start_agent("Elsewhere", workspace: team).create_campfire_bot!(bot_key: "7-elsewhere")
    elsewhere.hear(3, "Team room")

    with_admin do
      @agent.update!(tool_names: @agent.tool_names + [ "campfire_delete_room" ])
      call_tool("campfire_delete_room", { room: 3 })
    end
    assert elsewhere.reload.heard_in?(3)
  end

  test "past Campfire's sign-in limit, the agent is told to try again later" do
    stub_campfire
    stub_request(:post, "#{CAMPFIRE}/session").to_return(status: 429)
    @agent.create_campfire_bot!(bot_key: BOT_2)

    refused = with_admin { call_tool("campfire_make_room", { name: "Lisbon trip" }) }
    assert_equal "Campfire allows 10 sign-ins in 3 minutes and has had them. Try again in a few minutes.", refused[:result][:error]
  end

  test "campfire_delete_room waits for a person on a policy that asks" do
    stub_campfire
    stub_rooms
    @agent.create_campfire_bot!(bot_key: BOT_2)
    @agent.workspace.update!(approval_policy: "others")
    @agent.update!(tool_names: @agent.tool_names + [ "campfire_delete_room" ])

    assert_equal "waiting", with_admin { call_tool("campfire_delete_room", { room: 3 }, allow: false) }[:status]
    assert_not_requested :post, "#{CAMPFIRE}/rooms/3", body: hash_including("_method" => "delete")
  end

  test "the main room, open to everyone, is never deleted from here" do
    stub_campfire
    stub_rooms
    @agent.create_campfire_bot!(bot_key: BOT_2)
    @agent.update!(tool_names: @agent.tool_names + [ "campfire_delete_room" ])

    refused = with_admin { call_tool("campfire_delete_room", { room: 1 }) }
    assert_equal "Approved, but it failed: Room 1 is open to everyone; only a person deletes it, in Campfire.", refused[:result][:error]
    assert_not_requested :post, "#{CAMPFIRE}/rooms/1"
  end

  # A live case: ten administrator calls in three minutes, each its own
  # sign-in, met Campfire's limit, and campfire_make_room was refused.
  test "the administrator signs in once and keeps the session across calls, never signing out" do
    stub_campfire
    with_admin do
      assert DurableAssistants::Campfire.admin.lists_key?(BOT_2)
      assert_equal({ 1 => "All Talk" }, DurableAssistants::Campfire.admin.rooms_of(2))
      12.times { DurableAssistants::Campfire.admin.lists_key?(BOT_2) }
    end
    assert_requested :post, "#{CAMPFIRE}/session", body: hash_including("email_address" => "admin@example.com"), times: 1
    assert_not_requested :post, "#{CAMPFIRE}/session", body: hash_including("_method" => "delete")
    assert_requested(:get, "#{CAMPFIRE}/account/bots", times: 14) { it.headers["Cookie"].to_s.include?("session_token=signed%3D%3D--abc") }
  end

  test "a session Campfire no longer takes is signed in again, once, and the call goes on" do
    stub_campfire
    with_admin { assert DurableAssistants::Campfire.admin.lists_key?(BOT_2) }
    stub_request(:get, "#{CAMPFIRE}/account/bots").to_return(status: 302, headers: { "Location" => "#{CAMPFIRE}/session/new" }).then
      .to_return(body: recorded("bots-index"), headers: { "Content-Type" => "text/html" })
    with_admin { assert DurableAssistants::Campfire.admin.lists_key?(BOT_2) }
    assert_requested :post, "#{CAMPFIRE}/session", body: hash_including("email_address" => "admin@example.com"), times: 2

    stub_request(:get, "#{CAMPFIRE}/account/bots").to_return(status: 401)
    error = assert_raises(DurableAssistants::Campfire::Error) { with_admin { DurableAssistants::Campfire.admin.lists_key?(BOT_2) } }
    assert_match(/refused the administrator's session/, error.message)
    assert_requested :post, "#{CAMPFIRE}/session", body: hash_including("email_address" => "admin@example.com"), times: 3 # once more, not in a loop
  end

  test "a session refused after a change was made is not signed in again to make it twice" do
    stub_campfire
    with_admin { assert DurableAssistants::Campfire.admin.lists_key?(BOT_2) }
    stub_request(:get, "#{CAMPFIRE}/account/bots").to_return(status: 302, headers: { "Location" => "#{CAMPFIRE}/session/new" })
    error = assert_raises(DurableAssistants::Campfire::Error) do
      with_admin { DurableAssistants::Campfire.admin.create_bot(name: "Iris", webhook_url: "http://example-app/campfire/x") }
    end
    assert_match(/Check in Campfire/, error.message)
    assert_requested :post, "#{CAMPFIRE}/account/bots", times: 1
    assert_requested :post, "#{CAMPFIRE}/session", body: hash_including("email_address" => "admin@example.com"), times: 1
  end

  private
    # A delete asks every time: unless told not to, the person allows it, and it runs.
    def call_tool(tool, arguments, call_id: "c1", allow: true)
      conversation = @conversation ||= create_conversation(@agent)
      payload = invocation_payload(conversation, tool: tool, arguments: arguments, call_id: call_id)
      receive = -> { Invocation.receive(conversation, task_id: payload[:taskId], call_id: call_id, tool: tool, arguments: arguments, digest: payload[:digest]) }
      receive.()
      perform_enqueued_jobs(only: InvocationCallJob)
      if allow
        approve_if_waiting(conversation, call_id)
        receive.()
        perform_enqueued_jobs(only: InvocationCallJob)
      end
      receive.().deep_symbolize_keys
    end

    # Recorded with two bots, Iris (2) and Robin (3), the administrator (1)
    # and one more person, Sam (4); room 3 closed, room 1 open to everyone.
    def stub_rooms
      html = { headers: { "Content-Type" => "text/html" } }
      stub_request(:get, "#{CAMPFIRE}/account/bots").to_return(body: recorded("bots-index-two"), **html)
      stub_request(:get, "#{CAMPFIRE}/rooms/closeds/new").to_return(body: recorded("rooms-closeds-new"), **html)
      stub_request(:post, "#{CAMPFIRE}/rooms/closeds").to_return(status: 302, headers: { "Location" => "#{CAMPFIRE}/rooms/3" })
      stub_request(:get, "#{CAMPFIRE}/rooms/3").to_return(body: recorded("room-closed"), **html)
      stub_request(:get, "#{CAMPFIRE}/rooms/1").to_return(body: recorded("room-open"), **html)
      stub_request(:get, "#{CAMPFIRE}/rooms/closeds/3/edit").to_return(body: recorded("rooms-closeds-edit"), **html)
      stub_request(:post, "#{CAMPFIRE}/rooms/3").to_return(status: 302, headers: { "Location" => "#{CAMPFIRE}/" })
    end

    def with_admin(&)
      with_setting(:campfire, :url, CAMPFIRE) do
        with_setting(:campfire, :admin_email, "admin@example.com") do
          with_setting(:campfire, :admin_password, "correct-horse", &)
        end
      end
    end

    def recorded(page) = RECORDED.join("#{page}.html").read

    # The recorded bots page lists one bot, Iris; `named` lists it under another name.
    def stub_campfire(bots_new: recorded("bots-new"), named: "Iris")
      html = { headers: { "Content-Type" => "text/html" } }
      stub_request(:get, "#{CAMPFIRE}/session/new").to_return(body: recorded("session-new"), **html)
      stub_request(:post, "#{CAMPFIRE}/session").to_return(status: 302, headers: { "Location" => "#{CAMPFIRE}/", **SIGNED_IN })
      stub_request(:get, "#{CAMPFIRE}/account/bots/new").to_return(body: bots_new, **html)
      stub_request(:post, "#{CAMPFIRE}/account/bots").to_return(status: 302, headers: { "Location" => "#{CAMPFIRE}/account/bots" })
      stub_request(:get, "#{CAMPFIRE}/account/bots").to_return(body: recorded("bots-index").sub("<strong>Iris</strong>", "<strong>#{named}</strong>"), **html)
      stub_request(:get, "#{CAMPFIRE}/account/bots/2/edit").to_return(body: recorded("bots-edit"), **html)
      stub_request(:post, "#{CAMPFIRE}/account/bots/2").to_return(status: 302, headers: { "Location" => "#{CAMPFIRE}/account/bots" })
    end
end
