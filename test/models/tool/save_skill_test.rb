require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/skill_test_helper"

# An agent saves or archives its own skills (save_skill, archive_skill) under
# the rule that changes its instructions (Tool::SelfEdit, as change_yourself):
# a skill it reads is part of its instructions (agent/extensions.mjs).
class Tool::SaveSkillTest < ActiveSupport::TestCase
  include AgentTestHelper
  include SkillTestHelper
  include ActiveJob::TestHelper

  FOLDER = "/home/agent/trip".freeze

  setup do
    @alice = create_user(name: "Alice")
    @agent = @alice.agents.sole
    @conversation = create_conversation(@agent)
  end

  test "every agent has both, looked up, in a self-serve workspace too" do
    lookup = @agent.conversation.definition[:lookup].pluck(:name)
    assert_includes lookup, "save_skill"
    assert_includes lookup, "archive_skill"

    @agent.workspace.update!(self_serve: true)
    lookup = @agent.reload.conversation.definition[:lookup].pluck(:name)
    assert_includes lookup, "save_skill"
    assert_includes lookup, "archive_skill"
  end

  test "asks first where change_yourself would, and the skill is ready only once allowed" do
    assert @agent.asks_own_instruction_change?
    assert_equal :approval, @conversation.tool("change_yourself").asks
    assert_equal :approval, @conversation.tool("save_skill").asks

    files = { "SKILL.md" => skill_md, "scripts/plan.sh" => "echo hi" }
    assert_equal "waiting", save("c1", files)[:status]
    assert_not @agent.skills.exists?(name: "trip")

    @conversation.invocations.find_by!(call_id: "c1").approve!(by: @alice)
    assert_equal({ skill: "trip", saved: true }, save("c1", files)[:result])
    skill = @agent.skills.find_by!(name: "trip")
    assert skill.ready?
    assert_equal [ [ "scripts/plan.sh", "echo hi" ] ], skill.files.map { [ it.path, it.content ] }
  end

  test "goes straight through where the agent may change itself unasked" do
    @agent.update!(own_instruction_approval: false)
    assert_equal({ instructions: "saved" }, receive("change_yourself", { "instructions" => "Grow tomatoes." }, call_id: "c0")[:result])

    assert_equal({ skill: "trip", saved: true }, save("c1", { "SKILL.md" => skill_md, "scripts/plan.sh" => "echo hi" })[:result])
    assert @agent.skills.find_by!(name: "trip").ready?

    save("c2", { "SKILL.md" => skill_md("trip", "Use when planning a long trip."), "scripts/plan.sh" => "echo bye" })
    skill = @agent.skills.find_by!(name: "trip")
    assert_equal [ "ready", "echo bye" ], [ skill.state, skill.files.sole.content ], "its own edit, allowed, waits for no second review"
  end

  test "a call never asked about does not run once the setting asks" do
    @agent.update!(own_instruction_approval: false)
    save("c1", { "SKILL.md" => skill_md })
    @agent.update!(own_instruction_approval: true)

    pending = @conversation.reload.invocations.create!(task_id: "7", call_id: "c2", tool_name: "archive_skill", arguments: { "name" => "trip" }, digest: "d")
    error = assert_raises(Tool::Refusal) { Tool::ArchiveSkill.new(pending).call(name: "trip") }
    assert_equal Tool::ArchiveSkill::STALE, error.message
    assert @agent.skills.find_by!(name: "trip").ready?

    pending = @conversation.invocations.create!(task_id: "7", call_id: "c3", tool_name: "save_skill",
      arguments: { "name" => "trip", "files" => [ "#{FOLDER}/SKILL.md" ] }, digest: "d")
    error = assert_raises(Tool::Refusal) { Tool::SaveSkill.new(pending).call(name: "trip") }
    assert_equal Tool::SaveSkill::STALE, error.message
    assert_equal "Use when planning a trip.", @agent.skills.find_by!(name: "trip").description
  end

  test "a SKILL.md alone takes the same rule: asked first, ready only once allowed" do
    assert_equal "waiting", save("c1", { "SKILL.md" => skill_md })[:status]
    assert_not @agent.skills.exists?(name: "trip")

    @agent.update!(own_instruction_approval: false)
    save("c2", { "SKILL.md" => skill_md })
    assert @agent.skills.find_by!(name: "trip").ready?
  end

  test "the card shows the skill's name and files and holds to their bytes" do
    assert_equal "waiting", save("c1", { "SKILL.md" => skill_md, "references/a.md" => "A" })[:status]
    invocation = @conversation.invocations.find_by!(call_id: "c1")
    assert_equal "trip", invocation.details["skill"]
    assert_equal [ "SKILL.md (#{skill_md.bytesize} Bytes)", "references/a.md (1 Byte)" ], invocation.details["files"]
    assert invocation.preview["digest"].present?
  end

  test "an edit replaces the agent's own skill under the same rule; an installed one loses its GitHub pin" do
    owner = @agent.skills.from_folder(skill_folder("SKILL.md" => skill_md), github_repo: "acme/skills", github_path: "trip", github_ref: "main", github_sha: SHA)
    owner.save!
    @agent.update!(own_instruction_approval: false)

    save("c1", { "SKILL.md" => skill_md("trip", "Use when planning a trip.", "# Trip\n\nPack light.") })
    skill = owner.reload
    assert_equal [ "# Trip\n\nPack light.", "ready", nil, nil ], [ skill.body, skill.state, skill.github_repo, skill.github_sha ]
  end

  test "archive_skill takes the same rule, and an archived skill is neither listed nor read; saving its name brings it back" do
    @agent.update!(own_instruction_approval: false)
    save("c1", { "SKILL.md" => skill_md })

    assert_equal({ skill: "trip", archived: true }, receive("archive_skill", { "name" => "trip" }, call_id: "c2")[:result])
    skill = @agent.skills.find_by!(name: "trip")
    assert skill.archived?
    assert_not_includes @agent.reload.conversation.definition[:instructions], "<name>trip</name>"
    assert receive("read_skill", { "name" => "trip" }, call_id: "c3")[:isError]

    save("c4", { "SKILL.md" => skill_md })
    assert skill.reload.ready?

    @agent.update!(own_instruction_approval: true)
    assert_equal "waiting", receive("archive_skill", { "name" => "trip" }, call_id: "c5")[:status]
    assert skill.reload.ready?
  end

  test "an archived skill still counts toward the 32-skill limit" do
    @agent.update!(own_instruction_approval: false)
    (Agent::Part::LIMIT - 1).times { @agent.skills.create!(name: "s#{it}", description: "D.", body: "B.") }
    @agent.skills.create!(name: "old", description: "D.", body: "B.", state: "archived")

    assert_match "already has #{Agent::Part::LIMIT} skills", save("c1", { "SKILL.md" => skill_md })[:result][:error]
    assert_not @agent.skills.exists?(name: "trip")
  end

  test "another agent's skill is neither changed nor archived" do
    other = @agent.workspace.agents.create!(user: @alice, name: "Bea", instructions: "Help.", model: @agent.model)
    theirs = other.skills.from_folder(skill_folder("SKILL.md" => skill_md))
    theirs.save!
    @agent.update!(own_instruction_approval: false)

    outcome = receive("archive_skill", { "name" => "trip" }, call_id: "c1")
    assert outcome[:isError]
    assert_match "You have no skill called trip", outcome.dig(:result, :error)

    save("c2", { "SKILL.md" => skill_md("trip", "Mine.") })
    assert_equal [ "ready", "Use when planning a trip." ], theirs.reload.values_at(:state, :description)
    assert_equal "Mine.", @agent.skills.find_by!(name: "trip").description
  end

  test "a skill copied to another agent keeps its state: one waiting for review stays waiting, an archived one stays archived" do
    waiting = @agent.skills.from_folder(skill_folder("SKILL.md" => skill_md, "scripts/plan.sh" => "echo hi"))
    waiting.save!
    archived = @agent.skills.from_folder(skill_folder("SKILL.md" => skill_md("pack")))
    archived.update!(state: "archived")
    other = @agent.workspace.agents.create!(user: @alice, name: "Bea", instructions: "Help.", model: @agent.model)

    [ waiting, archived ].each { it.copy_to(other).save! }
    assert_equal({ "pack" => "archived", "trip" => "needs_review" }, other.skills.pluck(:name, :state).to_h)
  end

  test "a folder without its SKILL.md, with a file outside it, or naming another skill is refused" do
    @agent.update!(own_instruction_approval: false)
    assert_match "SKILL.md", save("c1", { "notes.md" => "x" })[:result][:error]
    assert_equal "List the folder's SKILL.md exactly once among the files.",
      save("c5", { "SKILL.md" => skill_md, "sub/SKILL.md" => skill_md })[:result][:error]
    assert_match "isn't in #{FOLDER}", save("c2", { "SKILL.md" => skill_md }, extra: { "/home/agent/other.md" => "x" })[:result][:error]
    assert_match "is called trip", save("c3", { "SKILL.md" => skill_md }, name: "pack")[:result][:error]
    assert_match "wasn't read", receive("save_skill", { "name" => "trip", "files" => [ "#{FOLDER}/SKILL.md" ] }, call_id: "c4")[:result][:error]
    assert_empty @agent.skills
  end

  private
    def save(call_id, files, name: "trip", extra: {})
      paths = files.transform_keys { "#{FOLDER}/#{it}" }.merge(extra)
      paths.each do |path, bytes|
        Upload.store(@conversation, task_id: 7, call_id: call_id, path: path, bytes: bytes.b, each: 1.megabyte, total: 5.megabytes)
      end
      # The card's preview is read from the files after the call waits (InvocationPreviewJob).
      perform_enqueued_jobs(only: InvocationPreviewJob) { receive("save_skill", { "name" => name, "files" => paths.keys }, call_id: call_id) }
    end

    def receive(tool, arguments, call_id:)
      @conversation.reload
      payload = invocation_payload(@conversation, tool: tool, arguments: arguments, call_id: call_id)
      Invocation.receive(@conversation, task_id: payload[:taskId], call_id: call_id, tool: tool,
        arguments: arguments, digest: payload[:digest]).deep_symbolize_keys
    end
end
