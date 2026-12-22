require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/push_test_helper"

# A computer records the image its Sprites are made from, and can be marked to
# keep its image. The legacy floor and remake notice were removed once nightly
# refresh moved Sprites onto Computer.current_image.
class ComputerImageTest < ActiveSupport::TestCase
  include AgentTestHelper
  include PushTestHelper
  include ActiveJob::TestHelper

  OLD = "registry.example/acme/assistants-agent:1111111".freeze
  CURRENT = "registry.example/acme/assistants-agent:4444444".freeze

  setup do
    install_sidecar_settings
    install_push_settings
    @owner = create_user(name: "Maya", email: "member@example.com")
    subscribe(@owner)
    @agent = @owner.agents.sole
    @conversation = create_conversation(@agent)
    @url = "#{SIDECAR}/v1/conversations/12/submissions"
    @sent = []
    stub_request(:post, @url).with { @sent << JSON.parse(it.body).fetch("content"); true }
      .to_return { { status: 202, body: { id: 60 + @sent.size }.to_json } }
    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({}))
      .to_return(body: { entries: [], cursor: nil }.to_json)
  end

  teardown do
    remove_push_settings
    remove_sidecar_settings
  end

  test "the image floor and older_image? remake notices are removed while historical notices still strip" do
    assert_not defined?(Computer::ImageFloor)
    assert_not Computer.method_defined?(:older_image?)
    assert_not Computer.method_defined?(:untold_older_image?)
    assert_not Computer.method_defined?(:image_told!)
    assert_equal "Hello", Message.without_notices("Hello#{Computer::OLDER_IMAGE_NOTICE}")

    sprite(image: OLD)
    with_setting(:pi_durable, :computer_image, CURRENT) do
      @conversation.submit("Hello", request_id: "first")
    end

    assert_equal 1, @sent.size
    assert @sent.none? { it.include?(Computer::OLDER_IMAGE) }
    assert_empty notices
    assert_nil @agent.computer.reload.image_told_at
  end

  test "a computer records the image it is made from; a local one has none" do
    with_setting(:pi_durable, :computer_image, CURRENT) do
      assert_equal CURRENT, @agent.create_computer!(provider: "sprites", state: "on").image
      other = create_user(name: "Bea").agents.sole
      assert_equal CURRENT, other.create_computer!(provider: "ssh", state: "off").reload.image, "an SSH computer's screen is a Sprite"
      local = create_user(name: "Cy").agents.sole
      assert_nil local.create_computer!(provider: "local", state: "on").reload.image
    end
    assert_equal CURRENT, @agent.computer.reload.image
  end

  # docs/computers.md, "Guest files": the sidecar leaves a kept Sprite's guest
  # files as its image made them, from its definition and its screen alike.
  test "a computer marked to keep its image says so to the sidecar, and only a Sprite's does" do
    computer = sprite(image: OLD)
    assert_not @agent.reload.conversation.definition[:computer].key?(:keepImage)

    computer.update!(keep_image: true)
    assert_equal({ provider: "sprites", name: computer.name, notesFile: true, keepImage: true }, @agent.reload.conversation.definition[:computer])

    computer.update!(provider: "local")
    assert_equal({ provider: "local", notesFile: true }, @agent.reload.conversation.definition[:computer])
  end

  test "opening a kept computer's screen asks the sidecar to keep its image too" do
    computer = sprite(image: OLD)
    asked = []
    original = DurableAssistants::PiDurable::Client.instance_method(:screen)
    DurableAssistants::PiDurable::Client.define_method(:screen) { |_access, _id, **options, &_block| asked << options }

    @agent.reload.conversation.screen { }
    computer.update!(keep_image: true)
    @agent.reload.conversation.screen { }

    assert_equal [ { computer: computer.name, size: nil }, { computer: computer.name, size: nil, keep_image: true } ], asked
    @agent.workspace.update!(self_serve: true)
    @agent.reload.conversation.screen { }
    assert_equal({ computer: computer.name, size: nil, keep_image: true, idle_stop: true }, asked.last, "a self-serve one sleeps when idle")
  ensure
    DurableAssistants::PiDurable::Client.define_method(:screen, original)
  end

  # docs/computers.md, "An older image": an operator marks Sprites b1 and b2
  # by their names, which end in the agent's id (Computer.named_after).
  test "the operator's runner command marks computers by name, and its twin clears them" do
    marked = [ @agent, create_user(name: "Bea").agents.sole ].map { sprite_for(it) }
    other = sprite_for(create_user(name: "Cy").agents.sole)
    ids = marked.map(&:agent_id)

    ids.each { Computer.find_by!(name: Computer.named_after(it)).update!(keep_image: true) }
    assert_equal [ true, true, false ], [ *marked, other ].map { it.reload.keep_image? }

    ids.each { Computer.find_by!(name: Computer.named_after(it)).update!(keep_image: false) }
    assert_equal [ false, false, false ], [ *marked, other ].map { it.reload.keep_image? }
    assert_raises(ActiveRecord::RecordNotFound) { Computer.find_by!(name: Computer.named_after(other.agent_id + 1000)) }
  end

  private
    def sprite_for(agent)
      agent.create_computer!(provider: "sprites", state: "on").tap { it.update_column(:image, OLD) }
    end

    def sprite(image:)
      @agent.create_computer!(provider: "sprites", state: "on").tap { it.update_column(:image, image) }
    end

    def notices
      enqueued_jobs.select { it["job_class"] == "Push::DeliveryJob" }.map { ActiveJob::Arguments.deserialize(it["arguments"]) }
    end
end
