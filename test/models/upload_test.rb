require "test_helper"
require_relative "../test_helpers/agent_test_helper"

class UploadTest < ActiveSupport::TestCase
  include AgentTestHelper

  setup do
    @agent = create_user(name: "Maya", email: "maya@example.test").agents.sole
    @conversation = create_conversation(@agent)
  end

  test "in_agent_home? is false without an on sprites or ssh computer" do
    assert_not Upload.in_agent_home?(@conversation, "/home/agent/report.pdf")

    local = @agent.create_computer!(provider: "local", state: "on")
    assert_not Upload.in_agent_home?(@conversation, "/home/agent/report.pdf")

    local.update!(provider: "sprites", state: "off")
    assert_not Upload.in_agent_home?(@conversation, "/home/agent/report.pdf")
  end

  test "in_agent_home? allows clean paths inside a sprites home and refuses traversal, sibling prefixes, and control bytes" do
    @agent.create_computer!(provider: "sprites", state: "on")

    assert Upload.in_agent_home?(@conversation, "/home/agent/report.pdf")
    assert Upload.in_agent_home?(@conversation, "/home/agent/docs/q4.pdf")

    [
      "/home/agent",
      "/home/agent/",
      "/home/agent-other/report.pdf",
      "/home/agent/../etc/passwd",
      "/home/agent/./report.pdf",
      "/home/agent//report.pdf",
      "/home/agent/dir/",
      "/home/agent/bad\0name.pdf",
      "/home/agent/bad\nname.pdf",
      "/home/agent/bad\rname.pdf"
    ].each do |path|
      assert_not Upload.in_agent_home?(@conversation, path), "#{path.inspect} should be refused"
    end
  end

  test "in_agent_home? uses an ssh computer's cleaned folder and refuses root or blank folders" do
    ssh = @agent.create_computer!(provider: "ssh", state: "on", ssh_host: "host.example.test", ssh_user: "maya", folder: "/srv/agent/work/")

    assert Upload.in_agent_home?(@conversation, "/srv/agent/work/notes.txt")
    assert_not Upload.in_agent_home?(@conversation, "/srv/agent/other/notes.txt")

    ssh.update_columns(folder: "/")
    assert_not Upload.in_agent_home?(@conversation.reload, "/etc/passwd")

    ssh.update_columns(folder: "")
    assert_not Upload.in_agent_home?(@conversation.reload, "/notes.txt")
  end
end
