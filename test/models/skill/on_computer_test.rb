require "test_helper"
require "rubygems/package"
require_relative "../../test_helpers/agent_test_helper"

class Skill::OnComputerTest < ActiveSupport::TestCase
  include AgentTestHelper

  ComputerStub = Data.define(:on?, :provider, :ssh?, :configured_ssh?, :folder, :agent)

  def computer_stub(on:, provider: "sprites", folder: nil, agent: nil)
    ComputerStub.new(on?: on, provider:, ssh?: provider == "ssh", configured_ssh?: provider == "configured_ssh", folder:, agent:)
  end

  setup { @agent = create_user.agents.sole }

  test "folder?, location, and on_computer? work on every running computer provider" do
    skill = @agent.skills.create!(name: "release-notes", description: "Writes release notes.", body: "Steps.")
    assert_not skill.folder?
    assert_equal "/home/agent/skills/release-notes", skill.location
    assert_not skill.on_computer?(computer_stub(on: true, provider: "sprites"))

    skill.files.create!(path: "notes.md", content: "Details\n", executable: false)
    assert skill.reload.folder?
    assert_not skill.on_computer?(nil)
    assert_not skill.on_computer?(computer_stub(on: false, provider: "sprites"))
    assert_not skill.on_computer?(computer_stub(on: false, provider: "boxd"))
    assert_not skill.on_computer?(computer_stub(on: false, provider: "ssh", folder: "/home/jordan/work"))

    sprites = computer_stub(on: true, provider: "sprites")
    boxd = computer_stub(on: true, provider: "boxd")
    ssh = computer_stub(on: true, provider: "ssh", folder: "/home/jordan/work/")
    local = computer_stub(on: true, provider: "local")

    assert skill.on_computer?(sprites)
    assert skill.on_computer?(boxd)
    assert skill.on_computer?(ssh)
    assert skill.on_computer?(local)

    assert_equal "/home/agent/skills/release-notes", skill.location(sprites)
    assert_equal "/home/agent/skills/release-notes", skill.location(boxd)
    assert_equal "/home/jordan/work/skills/release-notes", skill.location(ssh)
    assert_equal "skills/release-notes", skill.location(local)
  end

  test "to_markdown writes YAML frontmatter and stripped body and round-trips through Skill.from_markdown" do
    skill = @agent.skills.create!(name: "triage", description: "Triages incoming tickets.", body: "\n  Check queue first.  \n")
    markdown = skill.to_markdown

    assert_equal "---\nname: triage\ndescription: Triages incoming tickets.\n---\n\nCheck queue first.\n", markdown
    parsed = Skill.from_markdown(markdown)
    assert_equal [ "triage", "Triages incoming tickets.", "Check queue first." ], [ parsed.name, parsed.description, parsed.body ]
  end

  test "tarball packs SKILL.md and every bundled file with executable permissions preserved" do
    skill = @agent.skills.create!(name: "deploy-check", description: "Checks deploy state.", body: "Run the check.")
    skill.files.create!(path: "README.md", content: "Guide\n", executable: false)
    skill.files.create!(path: "bin/check", content: "#!/bin/sh\necho ok\n", executable: true)

    entries = {}
    Gem::Package::TarReader.new(StringIO.new(skill.reload.tarball)) do |tar|
      tar.each { |entry| entries[entry.full_name] = [ entry.header.mode, entry.read ] }
    end

    assert_equal 3, entries.size
    assert_equal [ 0o644, skill.to_markdown ], entries.fetch(Skill::Folder::MARKDOWN)
    assert_equal [ 0o644, "Guide\n" ], entries.fetch("README.md")
    assert_equal [ 0o755, "#!/bin/sh\necho ok\n" ], entries.fetch("bin/check")
  end
end
