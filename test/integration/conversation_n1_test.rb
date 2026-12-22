require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"
require_relative "../test_helpers/query_count_helper"

# Query-count regression test for ConversationsController#show: SQL query
# counts must stay O(1) as messages, invocations, approval cards, documents,
# background helpers, workspace members, agents, workspaces, and connectors double.
class ConversationN1Test < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include EmailTestHelper
  include QueryCountHelper

  setup do
    install_sidecar_settings
    install_email_settings
    sign_in_via_ajent
    @user = User.find_by!(oidc_sub: "42") # tenancy-ok: test reads the person it signed in
    @agent = @user.agents.sole
    name_agent(@agent, "Primary")
    @conversation = create_conversation(@agent)
    @members = [ @user ]
    @seq = 0
    @entry_seq = 0

    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/\d+})
      .to_return(body: { id: 12, status: "idle", entries: [], more: false }.to_json)
  end

  teardown do
    remove_email_settings
    remove_sidecar_settings
  end

  test "ConversationsController#show stays O(1) queries as conversation and workspace records double" do
    add_records(4)
    get conversation_page_path(@conversation)
    assert_response :ok

    baseline = queries_in do
      get conversation_page_path(@conversation)
      assert_response :ok
    end

    add_records(4)
    assert_same_queries(baseline) do
      get conversation_page_path(@conversation)
      assert_response :ok
    end
  end

  private
    def add_records(batch)
      batch.times do
        @seq += 1
        i = @seq

        member = create_user(name: "Member #{i}", email: "member#{i}@example.test")
        @agent.workspace.memberships.create!(user: member, role: "member")
        @members << member

        user_entry = next_entry
        @conversation.messages.create!(entry_key: user_entry.to_s, entry_id: user_entry,
          role: "user", content: "Turn #{i}", request_id: "user-#{i}", author: member)

        # 1. Waiting approval card (send_email)
        call_id = "call_#{i}"
        args = { "to" => [ "hotel#{i}@acme.example.test" ], "subject" => "Trip #{i}", "body" => "Night #{i}" }
        digest = Invocation.digest_for(@conversation, task_id: 1, call_id: call_id, tool: "send_email", arguments: args)
        Invocation.receive(@conversation, task_id: 1, call_id: call_id, tool: "send_email", arguments: args, digest: digest)

        # 2. Succeeded write_document invocation (renders document card)
        doc = @agent.documents.create!(title: "Doc #{i}")
        doc.revise("Body #{i}", by: "agent")
        doc_call = "doc_#{i}"
        @conversation.invocations.create!(task_id: "1", call_id: doc_call, tool_name: "write_document",
          arguments: { "title" => doc.title }, digest: "d-#{doc_call}", state: "succeeded",
          result: { "document_id" => doc.id })

        # 3. Background subagent tool_call + Helper record
        helper_call = "sub_#{i}"
        @conversation.helpers.create!(call_id: helper_call, task: "Check #{i}", state: "running")

        assistant_entry = next_entry
        @conversation.messages.create!(entry_key: assistant_entry.to_s, entry_id: assistant_entry,
          role: "assistant", content: "[tool: send_email] [tool: write_document] [tool: subagent]",
          tool_calls: [
            { "id" => call_id, "name" => "send_email" },
            { "id" => doc_call, "name" => "write_document" },
            { "id" => helper_call, "name" => "subagent", "arguments" => { "background" => true, "task" => "Check #{i}" } }
          ])

        result_entry = next_entry
        @conversation.messages.create!(entry_key: result_entry.to_s, entry_id: result_entry,
          role: "toolResult", content: "Done #{i}", tool_call_id: doc_call, tool_name: "write_document")

        helper_result = next_entry
        @conversation.messages.create!(entry_key: helper_result.to_s, entry_id: helper_result,
          role: "toolResult", content: "Checked #{i}", tool_call_id: helper_call, tool_name: "subagent")

        if i.even?
          invocation = @conversation.invocations.find_by!(call_id: call_id)
          invocation.approve!(by: @user)
          res_entry = next_entry
          @conversation.messages.create!(entry_key: res_entry.to_s, entry_id: res_entry,
            role: "toolResult", content: "Sent #{i}", tool_call_id: call_id, tool_name: "send_email")
        end

        @conversation.update!(last_entry_id: @entry_seq)

        # Extra workspace + sibling agent + waiting card
        extra_ws = @user.workspaces.create!(name: "Workspace #{i}")
        sibling = @user.start_agent("Agent #{i}", workspace: extra_ws)
        sibling_conv = sibling.conversation
        sibling_conv.messages.create!(entry_key: "1", entry_id: 1, role: "assistant", content: "Status #{i}")
        sibling_conv.update!(last_entry_id: 1, replied_at: Time.current)
        sib_call = "sib_#{i}"
        sib_args = { "to" => [ "x#{i}@acme.example.test" ], "subject" => "S#{i}", "body" => "B#{i}" }
        sib_digest = Invocation.digest_for(sibling_conv, task_id: 2, call_id: sib_call, tool: "send_email", arguments: sib_args)
        Invocation.receive(sibling_conv, task_id: 2, call_id: sib_call, tool: "send_email", arguments: sib_args, digest: sib_digest)

        @agent.workspace.mcp_servers.create!(user: @user, name: "svc_#{i}", url: "https://svc#{i}.example.test/mcp")
      end
    end

    def next_entry
      @entry_seq += 1
    end
end
