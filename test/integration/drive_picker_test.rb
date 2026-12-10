require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Google's Picker on a Drive connector's page: with drive.file the connector
# sees only the files it made or was given, and a file the person picks in the
# Picker is given to it. The Picker runs with the instance's own Google app,
# its browser key (CONNECTORS__GOOGLE__PICKER_API_KEY) and its project number,
# which starts the client ID. Only the person who signed the connector in
# opens it, since it runs on their Google sign-in.
class DrivePickerTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  GOOGLE = { client_id: "123456789012-abc.apps.googleusercontent.com", client_secret: "made-up-secret", picker_api_key: "made-up-browser-key" }.freeze

  setup do
    sign_in_via_ajent
    @user = User.find_by!(oidc_sub: "42") # tenancy-ok: the test reads the person it signed in
    @drive = connector(:drive)
  end

  test "the person who signed Drive in sees Choose files, with the browser key and project number, never their sign-in" do
    with_google_app do
      get connector_path(@drive)
      assert_select "button", text: "Choose files"
      assert_select "[data-controller~=drive-picker][data-drive-picker-api-key-value=?][data-drive-picker-app-id-value=?]", "made-up-browser-key", "123456789012"
      assert_no_match "drive-token", response.body
    end
  end

  test "no Choose files without the browser key, on another Google connector, or with the person's own Google app" do
    with_google_app(picker_api_key: nil) do
      get connector_path(@drive)
      assert_select "button", text: "Choose files", count: 0
    end
    with_google_app do
      get connector_path(connector(:calendar))
      assert_select "button", text: "Choose files", count: 0

      own = connector(:drive, name: "drive2", client_id: "999-own.apps.googleusercontent.com")
      get connector_path(own)
      assert_select "button", text: "Choose files", count: 0
    end
  end

  test "opening the Picker gets a current sign-in for it, not kept by the browser" do
    with_google_app do
      post connector_picker_path(@drive)
      assert_response :success
      assert_equal({ "token" => "drive-token" }, response.parsed_body)
      assert_match "no-store", response.headers["Cache-Control"]
    end
  end

  test "picked files are kept on the connector and listed on its page; a malformed id is refused" do
    with_google_app do
      post connector_picked_files_path(@drive), params: { files: [ { id: "1AbC_dEf-123456", name: "Budget 2027" }, { id: "1AbC_dEf-123456", name: "Budget 2027" } ] }
      assert_redirected_to connector_path(@drive)
      assert_equal [ { "id" => "1AbC_dEf-123456", "name" => "Budget 2027" } ], @drive.reload.picked_files

      follow_redirect!
      assert_select "#picked_files li", text: "Budget 2027"

      post connector_picked_files_path(@drive), params: { files: [ { id: "../files?x", name: "Nope" } ] }
      assert_equal [ "1AbC_dEf-123456" ], @drive.reload.picked_files.pluck("id")
    end
  end

  test "another member of the workspace neither sees Choose files nor opens the Picker on someone else's sign-in" do
    bob = create_user(name: "Bob")
    @drive.workspace.memberships.create!(user: bob, role: "member")
    sign_in_via_ajent(subject: "sub-bob", email: "bob@example.com", name: "Bob")

    with_google_app do
      get connector_path(@drive)
      assert_select "button", text: "Choose files", count: 0

      post connector_picker_path(@drive)
      assert_response :not_found
      post connector_picked_files_path(@drive), params: { files: [ { id: "1AbC_dEf-123456", name: "Budget" } ] }
      assert_response :not_found
      assert_empty @drive.reload.picked_files
    end
  end

  private
    def with_google_app(**changes, &)
      with_setting(:connectors, :apps, { google: GOOGLE.merge(changes) }, &)
    end

    def connector(kind, name: kind.to_s, **attributes)
      @user.mcp_servers.create!(**McpServer.gallery_attributes(kind), name: name, **attributes, tools: [], refreshed_at: Time.current,
        oauth_tokens: { "access_token" => "#{kind}-token", "refresh_token" => "r", "expires_at" => 1.hour.from_now.to_i })
    end
end
