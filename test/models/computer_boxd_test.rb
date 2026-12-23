require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# A boxd machine is an agent's computer only where the install lists boxd
# (PI_DURABLE__COMPUTERS); the sidecar's boxd key turns nothing on here. It
# runs the agent's files, shell and browser, and a screen its owner can watch
# (Computer#watchable?), and goes with its agent.
class ComputerBoxdTest < ActiveJob::TestCase
  include AgentTestHelper

  setup { @agent = create_user.agents.sole }

  test "boxd is offered only where the install lists it, whatever the boxd key" do
    previous = ENV["BOXD_API_KEY"]
    ENV["BOXD_API_KEY"] = "made-up-boxd-key"
    begin
      assert_not_includes Computer.providers(@agent), "boxd"
      assert_not @agent.build_computer(provider: "boxd", state: "on").valid?, "a key alone offers no boxd"

      with_setting(:pi_durable, :computers, %w[ sprites boxd ]) do
        assert_includes Computer.providers(@agent), "boxd"
        assert @agent.build_computer(provider: "boxd", state: "on").valid?
      end
    ensure
      ENV["BOXD_API_KEY"] = previous
    end
  end

  test "an agent set to boxd sends a boxd machine, and one on Sprites stays a Sprite" do
    with_setting(:pi_durable, :computers, %w[ sprites boxd ]) do
      sprite = create_user(name: "Bea").agents.sole
      sprite.create_computer!(provider: "sprites", state: "on")
      assert_equal "sprites", sprite.reload.conversation.definition[:computer][:provider], "never moved to boxd"

      @agent.create_computer!(provider: "boxd", state: "on")
      assert_equal({ provider: "boxd", name: @agent.computer.name, notesFile: true }, @agent.reload.conversation.definition[:computer])
      assert_equal "boxd", @agent.computer.platform
      assert_nil sprite.computer.platform
    end
  end

  test "a boxd agent gets the files, shell, browser, browser_upload and the desktop, never the screen tools or image refresh" do
    with_setting(:pi_durable, :computers, %w[ sprites boxd ]) do
      @agent.create_computer!(provider: "boxd", state: "on")
      @agent.reload
      assert_empty %w[ read write edit bash visit_website browser_upload desktop ] - @agent.sidecar_tool_names
      assert_not @agent.computer.screen?, "no card or saved sign-in on its screen"
      assert @agent.computer.watchable?
      assert_equal :not_sprite, @agent.computer.refresh_image[:reason]
    end
  end

  # Its screen goes to its owner alone, by screen_link or the screen page; a guest pass shows only a Sprite's.
  test "a boxd agent that is on gives its owner screen_link and a screen of their own, never one shared by pass" do
    with_setting(:pi_durable, :computers, %w[ sprites boxd ]) do
      @agent.create_computer!(provider: "boxd", state: "on")
      @agent.reload
      owner, conversation = @agent.user, @agent.conversation
      assert_includes @agent.own_tools.map(&:tool_name), "screen_link"
      assert_match "send them the link from screen_link, not a screenshot", @agent.definition([])[:instructions]

      assert conversation.screen?(person: owner)
      assert_not conversation.screen?(person: create_user(name: "Mallory")), "not another person's"
      assert_not conversation.shareable_screen?, "no guest pass"
      with_setting(:app, :url, "https://x.test") do
        link = Tool::ScreenLink.new(Struct.new(:conversation, :agent, :user).new(conversation, @agent, owner)).call.fetch(:link)
        assert_match %r{\Ax\.test/s/[0-9A-Za-z-]+\z}, link
      end

      @agent.computer.update!(state: "off")
      @agent.reload
      assert_not_includes @agent.own_tools.map(&:tool_name), "screen_link"
      assert_not @agent.conversation.screen?(person: owner)
    end
  end

  test "a boxd agent's screen asks the sidecar for its boxd machine, and a Sprite's names no platform" do
    urls = []
    original = Async::HTTP::Endpoint.method(:parse)
    Async::HTTP::Endpoint.define_singleton_method(:parse) { |url, *| urls << url; raise IOError }
    install_sidecar_settings
    with_setting(:pi_durable, :computers, %w[ sprites boxd ]) do
      sprite = create_user(name: "Bea").agents.sole
      sprite.create_computer!(provider: "sprites", state: "on")
      @agent.create_computer!(provider: "boxd", state: "on")
      [ sprite, @agent ].each do |agent|
        agent.reload.conversation.update_columns(durable_id: "12")
        assert_raises(DurableAssistants::PiDurable::Client::Error) { agent.conversation.screen { flunk "no screen opened" } }
      end
    end

    queries = urls.map { URI.decode_www_form(URI(it).query).to_h }
    assert_equal 2, queries.size
    assert_equal [ nil, "boxd" ], queries.map { it["platform"] }
    assert_equal @agent.computer.name, queries.last["computer"]
  ensure
    remove_sidecar_settings
    Async::HTTP::Endpoint.define_singleton_method(:parse, original)
  end

  test "a self-serve workspace is never offered boxd" do
    with_setting(:pi_durable, :computers, %w[ sprites boxd ]) do
      @agent.workspace.update!(self_serve: true)
      assert_equal [ "sprites" ], Computer.providers(@agent.reload)
    end
  end

  test "a self-serve workspace gets boxd only when PI_DURABLE__SELF_SERVE_BOXD is true, and its computer is on only while it is" do
    with_setting(:pi_durable, :computers, %w[ sprites boxd ]) do
      @agent.workspace.update!(self_serve: true)
      @agent.reload

      assert_not @agent.build_computer(provider: "boxd", state: "on").valid?, "off by default"

      with_setting(:pi_durable, :self_serve_boxd, true) do
        assert_equal %w[ sprites boxd ], Computer.providers(@agent)
        computer = @agent.create_computer!(provider: "boxd", state: "on")
        assert computer.on?
        assert_equal({ provider: "boxd", name: computer.name, idleStop: true, notesFile: true }, computer.descriptor)
      end

      assert_not @agent.computer.reload.on?, "turning self_serve_boxd back off fails closed"
    end
  end

  test "a boxd agent's machines are removed on boxd when it is deleted" do
    with_setting(:pi_durable, :computers, %w[ sprites boxd ]) do
      @agent.create_computer!(provider: "boxd", state: "on")
      @agent.conversation.update_columns(durable_id: "12")
      name = @agent.computer.name

      assert_enqueued_with(job: ComputerRemovalJob, args: [ @agent.user_id, @agent.id, name, %w[ 12 ], "boxd", { forget: true } ]) { @agent.destroy! }
    end
  end

  test "purging a person removes their boxd machines on boxd" do
    install_sidecar_settings
    with_setting(:pi_durable, :computers, %w[ sprites boxd ]) do
      @agent.create_computer!(provider: "boxd", state: "on")
      @agent.conversation.update_columns(durable_id: "12")
      removed = stub_request(:delete, "#{SIDECAR}/v1/conversations/12/computer")
        .with(query: hash_including(platform: "boxd", computer: @agent.computer.name)).to_return(body: "{}")

      User::Purge.new(@agent.user).purge!

      assert_requested removed
    end
  ensure
    remove_sidecar_settings
  end
end
