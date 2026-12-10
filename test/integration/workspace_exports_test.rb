require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# The owner's export of a workspace: its owner asks for it on its page
# (WorkspaceExportJob makes it), and its link, on that page and in her mail,
# opens a page whose Download button downloads the zip, since link previews
# open links too. The link is signed, for the owner alone, for 24 hours:
# anyone else, a changed link or an old one finds nothing.
class WorkspaceExportsTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, ActiveJob::TestHelper

  setup do
    # Both on the install's list (config/access.yml), so both may sign in.
    @owner = create_user(name: "Marco", email: "operator@example.com")
    @workspace = Workspace.make(name: "Home", owner: @owner)
    @member = create_user(name: "Robin", email: "member@example.com")
    @workspace.memberships.create!(user: @member, role: "member")
    sign_in_via_ajent(subject: "sub-marco", email: "operator@example.com", name: "Marco")
  end

  test "the owner asks for her export on the workspace's page, and is told it is on its way" do
    get workspace_path(@workspace)
    assert_select "#export button", text: "Export your data"

    assert_enqueued_with(job: WorkspaceExportJob, args: [ @workspace ]) do
      post workspace_export_path(@workspace)
    end
    assert_redirected_to workspace_path(@workspace)
    follow_redirect!
    assert_select ".flash", text: /on its way/
  end

  test "once it is made, her page links to it, and the link's Download downloads the zip" do
    perform_enqueued_jobs(only: WorkspaceExportJob) { post workspace_export_path(@workspace) }

    get workspace_path(@workspace)
    link = css_select("#export a").find { it.text == "Download your export" }
    assert link, "a link to the export"

    get link["href"]
    assert_response :success
    assert_select "button", text: "Download"
    assert_nil response.headers["Content-Disposition"], "opening the link downloads nothing"

    post "#{link["href"]}/download"
    assert_response :success
    assert_equal "application/zip", response.media_type
    assert_match(/\Aattachment;.*\.zip/, response.headers["Content-Disposition"])
    assert_equal @workspace.export.download, response.body
  end

  test "a member who isn't its owner can't ask for it, and finds nothing at the owner's link" do
    attach_export
    token = @workspace.generate_token_for(:export)
    sign_in_via_ajent(subject: "sub-robin", email: "member@example.com", name: "Robin")

    get workspace_path(@workspace)
    assert_select "#export", count: 0
    assert_no_enqueued_jobs(only: WorkspaceExportJob) do
      post workspace_export_path(@workspace)
    end
    assert_response :not_found

    get export_path(token)
    assert_response :not_found
    post export_download_path(token)
    assert_response :not_found
    assert_nil response.headers["Content-Disposition"], "no download"
  end

  test "a link more than 24 hours old finds nothing" do
    attach_export
    token = @workspace.generate_token_for(:export)

    travel 24.hours + 1.minute do
      get export_path(token)
      assert_response :not_found
      post export_download_path(token)
      assert_response :not_found
      assert_nil response.headers["Content-Disposition"], "no download"
    end
  end

  test "a zip more than 24 hours old has no link, even a new one" do
    attach_export
    travel 24.hours + 1.minute do
      token = @workspace.generate_token_for(:export)
      post export_download_path(token)
      assert_response :not_found

      get workspace_path(@workspace)
      assert_select "#export a", text: "Download your export", count: 0
    end
  end

  test "a changed link, or one for an older zip, finds nothing" do
    attach_export
    old = @workspace.generate_token_for(:export)
    attach_export
    token = @workspace.generate_token_for(:export)

    [ old, token.succ, "#{token}x", "nonsense" ].each do |changed|
      post export_download_path(changed)
      assert_response :not_found
    end
  end

  test "once she hands the workspace to another, her link finds nothing" do
    attach_export
    token = @workspace.generate_token_for(:export)
    @workspace.memberships.find_by!(user: @member).take_ownership

    post export_download_path(token)
    assert_response :not_found
  end

  private
    def attach_export
      @workspace.export.attach(io: StringIO.new("zipped"), filename: "home-export.zip", content_type: "application/zip")
      @workspace.reload
    end
end
