require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

# A Sprite computer may name its own Sprites service (computers.sprite_service),
# which deploy configures for the sidecar as SPRITES_<NAME>_URL and
# SPRITES_<NAME>_TOKEN (agent/computers.mjs). Rails keeps only the name, never a
# URL or a token; unnamed, the install's SPRITES_URL and SPRITES_TOKEN.
class Computer::SpriteServiceTest < ActiveSupport::TestCase
  include AgentTestHelper, ActiveJob::TestHelper

  setup do
    install_sidecar_settings
    @agent = create_user(name: "Maya", email: "maya@example.test").agents.sole
    @computer = @agent.create_computer!(provider: "sprites", state: "on")
    @conversation = create_conversation(@agent)
  end

  teardown { remove_sidecar_settings }

  test "the definition names the service only when the computer has one, and nothing of a URL or token" do
    assert_not @computer.descriptor.key?(:service)
    @computer.update!(sprite_service: "example")
    assert_equal "example", @computer.descriptor[:service]
    assert_equal "example", @conversation.reload.definition.dig(:computer, :service)
    assert_no_match(/token|url/i, @computer.descriptor.to_json)
  end

  test "an empty service, however it was stored, is none: no call ever says service with no name" do
    Computer.connection.exec_update("UPDATE computers SET sprite_service = '' WHERE id = #{Integer(@computer.id)}") # tenancy-ok: this test's own row, past the normalizer
    assert_equal "", @computer.reload.sprite_service
    assert_equal({ computer: @computer.name }, @computer.sidecar_target)
    assert_not @computer.descriptor.key?(:service)
  end

  test "a service is a plain lower-case name, a blank one is none, and only a Sprite computer has one" do
    [ "Example", "ex-ample", "ex_ample", "1st", "a" * 33 ].each do |bad|
      @computer.sprite_service = bad
      assert_not @computer.valid?, bad
    end
    @computer.sprite_service = " "
    assert @computer.valid?
    assert_nil @computer.sprite_service

    @computer.update_columns(provider: "boxd")
    @computer.sprite_service = "example"
    @computer.validate
    assert @computer.errors.of_kind?(:sprite_service, :present), @computer.errors.full_messages.to_sentence
  end

  test "moving a computer to another service changes only that: its row, its agent and its Sprite's name stay" do
    before = @computer.attributes.except("sprite_service", "updated_at")
    @computer.update!(sprite_service: "example")
    assert_equal before, @computer.reload.attributes.except("sprite_service", "updated_at")
    assert_equal "example", @computer.sprite_service
    assert_equal 1, Computer.where(agent: @agent).count
  end

  test "the screen, and the lookups of a cold disk and an image, name the computer's service" do
    @computer.update!(sprite_service: "example")
    looked = stub_request(:get, "#{SIDECAR}/v1/conversations/12/computer")
      .with(query: hash_including(computer: @computer.name, service: "example"))
      .to_return(status: 200, body: { waking: "cold", image: nil }.to_json)
    assert @conversation.waking_from_cold?
    @conversation.look_up_sprite_image
    assert_requested looked, times: 2

    asked = []
    original = DurableAssistants::PiDurable::Client.instance_method(:screen)
    DurableAssistants::PiDurable::Client.define_method(:screen) { |_access, _id, computer:, service: nil, **, &_block| asked << [ computer, service ] }
    @conversation.screen { }
    @conversation.screen(retained: true) { }
    assert_equal [ [ @computer.name, "example" ], [ nil, nil ] ], asked, "a retained screen is an SSH computer's Sprite, on the install's"
  ensure
    DurableAssistants::PiDurable::Client.define_method(:screen, original) if original
  end

  test "a deleted agent's Sprites are removed from its computer's service" do
    @computer.update!(sprite_service: "example")
    on_service = ->(args) { args.last == { service: "example", forget: true } && args[2] == @computer.name }
    assert_enqueued_with(job: ComputerRemovalJob, args: on_service) { @agent.destroy! }
  end
end
