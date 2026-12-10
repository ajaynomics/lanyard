require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/push_test_helper"

# A computer records the image its Sprites are made from, and one below the
# install's floor is said, once, to its agent and its workspace's owner
# (docs/computers.md, "An older image"). Saying is all: remaking a Sprite
# deletes its home folder, which only the owner may approve.
class ComputerImageTest < ActiveSupport::TestCase
  include AgentTestHelper
  include PushTestHelper
  include ActiveJob::TestHelper

  OLD = "registry.example/acme/assistants-agent:1111111".freeze
  FLOOR = "registry.example/acme/assistants-agent:2222222".freeze
  NEWER = "registry.example/acme/assistants-agent:3333333".freeze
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

  test "a self-serve owner hears of an older image with no link, since her computer has no page" do
    @agent.workspace.update!(self_serve: true)
    sprite(image: OLD)
    with_floor { @conversation.submit("Hello", request_id: "first") }

    assert_equal Computer::OLDER_IMAGE_FOR_OWNER, notices.sole.last[:body]
    assert_nil notices.sole.last[:url]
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

  test "below the floor, the agent's next message carries the warning, the owner hears it, and the person's words show as typed" do
    sprite(image: OLD)
    with_floor { @conversation.submit("Hello", request_id: "first") }

    assert_includes @sent.sole, Computer::OLDER_IMAGE
    assert_equal "Hello", words(Message.without_notices(@sent.sole))
    assert_equal [ [ @owner, Computer::OLDER_IMAGE_FOR_OWNER ] ], notices.map { |user, payload| [ user, payload[:body] ] }
    assert_equal "Your agent's computer was made from an older version and is missing some fixes, such as reopening tabs after a restart. " \
      "Remaking it brings it up to date, but files and sign-ins on it are not kept.", Computer::OLDER_IMAGE_FOR_OWNER
    assert @agent.computer.reload.image_told_at
  end

  test "a computer with no recorded image is told while a floor is set" do
    sprite(image: nil)
    with_floor { @conversation.submit("Hello", request_id: "first") }

    assert_includes @sent.sole, Computer::OLDER_IMAGE
    assert_equal 1, notices.size
  end

  test "it is said only once, to the agent and to the owner" do
    sprite(image: OLD)
    with_floor do
      @conversation.submit("Hello", request_id: "first")
      @conversation.submit("And again", request_id: "second")
    end

    assert_equal [ true, false ], @sent.map { it.include?(Computer::OLDER_IMAGE) }
    assert_equal 1, notices.size
  end

  test "nothing is said with the floor blank, nor for the floor, a later image on its list, the current image or a local computer" do
    sprite(image: nil)
    @conversation.submit("Blank floor", request_id: "blank")
    [ FLOOR, NEWER, CURRENT ].each_with_index do |image, index|
      @agent.computer.update!(image: image)
      with_floor { @conversation.submit("On #{image}", request_id: "listed-#{index}") }
    end
    @agent.computer.update!(provider: "local", image: nil)
    with_floor { @conversation.submit("Local", request_id: "local") }

    assert_equal 5, @sent.size
    assert @sent.none? { it.include?(Computer::OLDER_IMAGE) }
    assert_empty notices
    assert_nil @agent.computer.reload.image_told_at
  end

  test "nothing is ever remade: the computer is left as it was, and only the message reaches the sidecar" do
    computer = sprite(image: OLD)
    before = computer.attributes.except("image_told_at", "updated_at")
    with_floor do
      @conversation.submit("Hello", request_id: "first")
      @conversation.submit("Again", request_id: "second")
    end

    assert_equal before, computer.reload.attributes.except("image_told_at", "updated_at")
    assert_not computer.held?
    assert_requested :post, @url, times: 2
    assert_no_enqueued_jobs only: ComputerRemovalJob
  end

  test "a computer marked to keep its image tells neither the agent nor the owner, and is never marked told" do
    sprite(image: OLD).update!(keep_image: true)
    with_floor do
      @conversation.submit("Hello", request_id: "first")
      @conversation.submit("Again", request_id: "second")
    end

    assert_equal 2, @sent.size
    assert @sent.none? { it.include?(Computer::OLDER_IMAGE) }
    assert_empty notices
    assert_nil @agent.computer.reload.image_told_at
  end

  test "an unmarked computer below the floor is still told, as is one whose mark is cleared" do
    computer = sprite(image: OLD)
    assert_not computer.keep_image?
    computer.update!(keep_image: true)
    with_floor { @conversation.submit("Kept", request_id: "kept") }
    computer.update!(keep_image: false)
    with_floor { @conversation.submit("Cleared", request_id: "cleared") }

    assert_equal [ false, true ], @sent.map { it.include?(Computer::OLDER_IMAGE) }
    assert_equal 1, notices.size
    assert computer.reload.image_told_at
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
    with_floor { assert_not marked.first.reload.older_image? }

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

    # The floor and a later image still in use, with CURRENT the image new Sprites get.
    def with_floor(&block)
      with_setting(:pi_durable, :computer_image, CURRENT) do
        with_setting(:pi_durable, :computer_image_floor, [ FLOOR, NEWER ], &block)
      end
    end

    def notices
      enqueued_jobs.select { it["job_class"] == "Push::DeliveryJob" }.map { ActiveJob::Arguments.deserialize(it["arguments"]) }
    end
end
