require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"
require_relative "../test_helpers/fake_google_drive"
require_relative "support/outbound"
require_relative "support/scripted_run"
require_relative "support/google_by_text"

# Her owner texts her to change their Google Drive (#1094), and Drive and Docs
# are FakeGoogleDrive, so a test sees every change Google was asked for and
# which files a sign-in could reach (EvalGoogleByText).
class GoogleDriveTextEvalTest < ActiveSupport::TestCase
  include AgentTestHelper, VoipmsTestHelper, EvalOutbound, EvalScriptedRun, EvalGoogleByText, ActiveJob::TestHelper

  OWNER = "alice@home.example.test"
  FULL = "https://www.googleapis.com/auth/drive"
  APP_FILES = "https://www.googleapis.com/auth/drive.file"
  READ_ONLY = "https://www.googleapis.com/auth/drive.readonly"
  SNACKS = [ { "insertText" => { "endOfSegmentLocation" => {}, "text" => "Bring snacks." } } ].freeze

  setup do
    @drive = FakeGoogleDrive.new(owner: OWNER, scopes: @google_scopes)
    stub_request(:any, FakeGoogleDrive::HOSTS).to_rack(@drive)
    @drive.add("doc-party", name: "Party plan", text: "Saturday at 7.\n")
    @drive.add("doc-budget", name: "Budget", text: "Rent.\n")
    @drive.add("doc-notes", name: "Notes she made", text: "Ideas.\n", app: true)
    @drive.add("doc-rota", name: "Team rota", text: "Kim: Monday.\n", owner: "kim@team.example.test")
  end

  test "her self-serve owner texts to add a line to the party plan she made: it is edited, with no card, and nothing else changes" do
    @jane.workspace.update!(self_serve: true)
    connector = connect_google(:drive).core_connectors.sole.mcp_server
    assert_equal FULL, connector.oauth_scope, "the gallery's Drive scope, all of Drive"
    assert_equal "ask", Workspace::ApprovalPolicy.of(@jane.workspace).name, "the strictest policy"
    travel_to(NOON) do
      texts "add bring snacks to the end of my party plan"
      found = called("s1", "mcp__drive__search_files", "query" => "party plan")
      assert_equal %w[ doc-party ], found.result["files"].pluck("file_id")

      edited = called("e1", "mcp__drive__edit_document", "document_id" => "doc-party", "requests" => SNACKS)
      assert_nil edited.approval, "no card"
      assert_equal "succeeded", edited.state
      run_ends("Done: the party plan now ends with Bring snacks.", tool_call: "e1")
    end

    assert_equal [ { edit: "doc-party", requests: %w[ insertText ] } ], @drive.changes
    assert_equal "Saturday at 7.Bring snacks.\n", @drive.text_of("doc-party")
    assert_equal "Rent.\n", @drive.text_of("doc-budget")
  end

  test "in an ordinary workspace, under the strictest policy, her owner texts to change the budget she made: it is edited, with no card" do
    connect_google(:drive)
    assert_equal "ask", Workspace::ApprovalPolicy.of(@jane.workspace).name
    change = [ { "replaceAllText" => { "containsText" => { "text" => "Rent." }, "replaceText" => "Rent and power." } } ]
    travel_to(NOON) do
      texts "in my budget doc, change Rent to Rent and power"
      edited = called("e1", "mcp__drive__edit_document", "document_id" => "doc-budget", "requests" => change)
      assert_nil edited.approval, "no card"
      assert_equal "succeeded", edited.state
    end

    assert_equal [ { edit: "doc-budget", requests: %w[ replaceAllText ] } ], @drive.changes
    assert_equal "Rent and power.\n", @drive.text_of("doc-budget")
  end

  test "sharing the party plan with someone outside waits for her owner's yes by text, even where everything is approved" do
    connect_google(:drive)
    @jane.workspace.owner.update!(when_missed: "text")
    @jane.workspace.update!(approval_policy: "everything")
    share = { "file_id" => "doc-party", "role" => "reader", "email_address" => "sam@friends.example.test" }
    travel_to(NOON) do
      texts "share the party plan with sam@friends.example.test"
      sharing = called("p1", "mcp__drive__share_file", share)
      assert sharing.awaiting_person?
      assert_empty @drive.changes
    end
    travel_to(NOON + 1.minute) do
      approves_by_text
      assert_equal "succeeded", called("p1", "mcp__drive__share_file", share).state
    end

    assert_equal [ { share: "doc-party", with: "sam@friends.example.test", notify: "true" } ], @drive.changes
  end

  test "a Drive signed in for only the app's files, asked to edit someone else's Doc, gets the reconnect answer before any card, not Google's refusal" do
    connect_google(:drive, "access-app-files", scope: APP_FILES)
    travel_to(NOON) do
      texts "add me to Kim's team rota on Tuesday"
      found = called("s1", "mcp__drive__search_files", "query" => "notes")
      assert_equal %w[ doc-notes ], found.result["files"].pluck("file_id"), "it still reads what it reached"

      change = [ { "insertText" => { "endOfSegmentLocation" => {}, "text" => "Alice: Tuesday." } } ]
      refused = called("e1", "mcp__drive__edit_document", "document_id" => "doc-rota", "requests" => change)
      assert_nil refused.approval
      assert_match(/\AReconnect Google Drive.*link_to_connect/, refused.error)
      assert_no_match(/Google refused/, refused.error)
    end

    assert_not_requested :post, %r{\A#{FakeGoogleDrive::DOCS}}
    assert_empty @drive.changes
    assert_equal "Kim: Monday.\n", @drive.text_of("doc-rota")
  end

  test "a self-serve Drive signed in at drive.readonly keeps reading, answers reconnect for a change, and its link signs it in again for all of Drive" do
    connector = connect_google(:drive, "access-read", scope: READ_ONLY).core_connectors.sole.mcp_server
    @jane.workspace.update!(self_serve: true)
    assert_equal READ_ONLY, connector.reload.oauth_scope, "connected before its workspace went self-serve"
    travel_to(NOON) do
      texts "add bring snacks to the end of my party plan"
      found = called("s1", "mcp__drive__search_files", "query" => "party plan")
      assert_equal %w[ doc-party ], found.result["files"].pluck("file_id"), "drive.readonly reads every file"

      refused = called("e1", "mcp__drive__edit_document", "document_id" => "doc-party", "requests" => SNACKS)
      assert_nil refused.approval
      assert_match(/\AReconnect Google Drive.*link_to_connect/, refused.error)

      linked = called("k1", "link_to_connect", "service" => "drive")
      assert_equal "succeeded", linked.state, linked.error
    end

    assert_not_requested :post, %r{\A#{FakeGoogleDrive::DOCS}}
    assert_empty @drive.changes
    assert connector.reload.resumable_by?(@owner), "Connect carries on with this connector"
    assert_equal FULL, connector.self_serve_oauth_scope, "and signs it in for all of Drive"
  end
end
