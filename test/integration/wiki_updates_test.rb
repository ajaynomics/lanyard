require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/mcp_test_helper"

class WikiUpdatesTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include McpTestHelper
  include ActiveJob::TestHelper

  WIKI = "https://wiki.example.test/mcp".freeze
  PAGE_ID = "00000000-0000-4000-8000-000000000001".freeze
  METADATA = { "id" => PAGE_ID, "title" => "Team handbook", "url" => "https://wiki.example.test/doc/team-handbook" }.freeze
  BEFORE = ("An unchanged opening line.\n\n" * 1_000).freeze
  AFTER = ("An unchanged closing line.\n\n" * 1_000).freeze
  OLD = "The old paragraph.".freeze
  EDIT = "The new paragraph.".freeze
  PAGE = "#{BEFORE}#{OLD}\n\n#{AFTER}".freeze

  setup do
    install_sidecar_settings
    x = Rails.application.config.x
    @entries = x.install_connectors
    x.install_connectors = { wiki: @entries.fetch(:wiki).merge(url: WIKI, api_key: nil) }
    @user = create_user
    @conversation = create_conversation(@user.agents.sole)
    @user.personal_workspace.install_connectors.create!(name: "wiki", api_key: "synthetic-key")
    @page = PAGE.dup
    @writes = []
    stub_mcp_server(url: WIKI,
      tools: [ mcp_tool("update_document", annotations: { readOnlyHint: false }), mcp_tool("fetch", annotations: { readOnlyHint: true }) ],
      calls: { "update_document" => method(:update_page), "fetch" => ->(_) { { content: [ text_block(@page) ] } } })
    McpServer.turn_on(@user.personal_workspace, "wiki")
    perform_enqueued_jobs(only: McpServerRefreshJob)
  end

  teardown do
    Rails.application.config.x.install_connectors = @entries
    remove_sidecar_settings
  end

  {
    "patch" => "#{BEFORE}#{EDIT}\n\n#{AFTER}",
    "append" => "#{PAGE}\n\n#{EDIT}",
    "prepend" => "#{EDIT}\n\n#{PAGE}"
  }.each do |mode, expected_page|
    test "#{mode} saves the edit to a 56 KB wiki page and returns only an edit receipt" do
      arguments = { "id" => PAGE_ID, "editMode" => mode, "text" => EDIT }
      arguments["findText"] = OLD if mode == "patch"
      done = run_update(arguments)

      assert_equal [ arguments ], @writes
      assert @page == expected_page, "the stored page should contain exactly the intended edit"
      assert_equal "done", done["status"]
      assert_equal false, done["isError"]
      result = done.fetch("result")
      assert_equal %w[ id success title url ], result.keys.sort
      assert_equal({ "success" => true, **METADATA }, result)
      assert_nil done["file"]
      assert_empty @conversation.invocations.sole.held_files
    end
  end

  test "a patch that lands with an unexpected response never echoes the page" do
    @patch_response = { structuredContent: { document: METADATA.merge("text" => PAGE) }, content: [] }
    arguments = { "id" => PAGE_ID, "editMode" => "patch", "findText" => OLD, "text" => EDIT }
    done = run_update(arguments)

    assert_equal [ arguments ], @writes
    assert @page == "#{BEFORE}#{EDIT}\n\n#{AFTER}", "the provider should have applied the edit"
    assert_equal "done", done["status"]
    assert_equal false, done["isError"]
    result = done.fetch("result")
    assert_equal %w[ note receipt ], result.keys.sort
    assert_equal "unavailable", result["receipt"]
    assert_equal "The edit may have landed. Use fetch to check the page before retrying.", result["note"]
    assert_nil done["file"]
    assert_empty @conversation.invocations.sole.held_files
    assert_requested(:post, WIKI, times: 1) { |request| JSON.parse(request.body)["method"] == "tools/call" }
  end

  test "replace and omitted edit mode keep the provider's acknowledgement" do
    [ { "editMode" => "replace" }, {} ].each_with_index do |mode, index|
      done = run_update({ "id" => PAGE_ID, "text" => "Replacement #{index}" }.merge(mode), call_id: "update_#{index}")

      assert_equal false, done["isError"]
      assert_equal({ "text" => acknowledgement.to_json }, done["result"])
      assert_equal "Replacement #{index}", @page
    end
  end

  test "a refused patch keeps its error and does not save an edit" do
    done = run_update({ "id" => PAGE_ID, "editMode" => "patch", "findText" => "Missing", "text" => EDIT })

    assert_equal true, done["isError"]
    assert_equal({ "error" => "Approved, but it failed: mcp__wiki__update_document failed: Patch text not found." }, done["result"])
    assert @page == PAGE
  end

  test "a wiki fetch still returns the page without asking for approval" do
    @page = "A short page to read."
    assert_equal "waiting", invoke("fetch", { "id" => PAGE_ID }, "read")["status"]
    refute @conversation.invocations.sole.awaiting_person?
    perform_enqueued_jobs(only: InvocationCallJob)
    done = invoke("fetch", { "id" => PAGE_ID }, "read")

    assert_equal false, done["isError"]
    assert_equal({ "text" => @page }, done["result"])
    assert_empty @writes
  end

  test "a wiki connector without the install opt-in keeps its full acknowledgement" do
    Rails.application.config.x.install_connectors.fetch(:wiki).delete(:compact_document_updates)
    done = run_update({ "id" => PAGE_ID, "editMode" => "append", "text" => EDIT })

    assert_equal false, done["isError"]
    assert_equal({ "text" => acknowledgement.to_json }, done["result"])
  end

  private
    def invoke(name, arguments, call_id)
      payload = invocation_payload(@conversation, tool: "mcp__wiki__#{name}", arguments: arguments, call_id: call_id)
      post "/agent/invocations", params: payload, headers: rails_bearer, as: :json
      assert_response :ok
      response.parsed_body
    end

    def run_update(arguments, call_id: "update")
      writes = @writes.size
      assert_equal "waiting", invoke("update_document", arguments, call_id)["status"]
      invocation = @conversation.invocations.find_by!(call_id: call_id)
      assert invocation.awaiting_person?
      assert_equal writes, @writes.size
      invocation.approve!(by: @user)
      assert_equal "waiting", invoke("update_document", arguments, call_id)["status"]
      perform_enqueued_jobs(only: InvocationCallJob)
      invoke("update_document", arguments, call_id)
    end

    # Outline 1.12.0 returns metadata and Markdown separately for a patch,
    # and a single JSON acknowledgement for append, prepend and replace.
    def update_page(arguments)
      @writes << arguments
      text = arguments.fetch("text")
      case arguments["editMode"]
      when "patch"
        return { isError: true, content: [ text_block("Patch text not found.") ] } unless @page.sub!(arguments.fetch("findText"), text)
        @patch_response || { content: [ text_block(document: METADATA.merge("revision" => 2), breadcrumb: "Handbooks"), text_block(@page) ] }
      else
        @page = case arguments["editMode"]
        when "append" then "#{@page}\n\n#{text}"
        when "prepend" then "#{text}\n\n#{@page}"
        else text
        end
        { content: [ text_block(acknowledgement) ] }
      end
    end

    def acknowledgement = { "success" => true, **METADATA, "breadcrumb" => "Handbooks" }
    def text_block(value) = { type: "text", text: value.is_a?(String) ? value : value.to_json }
end
