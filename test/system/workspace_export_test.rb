require "application_system_test_case"
require "zip"
require_relative "../test_helpers/agent_test_helper"

# The owner's export in a browser: she asks for it on her workspace's page,
# and once it is made she follows its link and downloads the zip, which holds
# her assistant's notes.
class WorkspaceExportTest < ApplicationSystemTestCase
  include AgentTestHelper, ActiveJob::TestHelper

  setup do
    install_sidecar_settings
    @downloads = Dir.mktmpdir("export-downloads")
  end

  teardown do
    FileUtils.rm_rf(@downloads)
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "the owner asks for her export and downloads the zip from its link" do
    sign_in_via_ajent(subject: "owner", email: "owner@example.com", name: "Owner")
    owner = User.find_by!(oidc_sub: "owner") # tenancy-ok: the person this test signed in
    workspace = Workspace.make(name: "Home", owner: owner)
    agent = owner.start_agent("Maya", workspace: workspace)
    agent.memory_lines.remember("dentist", "Fridays only.")
    page.driver.browser.execute_cdp("Browser.setDownloadBehavior", behavior: "allow", downloadPath: @downloads)

    visit workspace_path(workspace)
    click_on "Export your data"
    assert_selector "#export [role=status]", text: /Its link will be here/
    perform_enqueued_jobs(only: WorkspaceExportJob)

    visit workspace_path(workspace)
    click_on "Download your export"
    click_on "Download"

    wait_until("the zip to download") { Dir.glob(File.join(@downloads, "*.zip")).any? && Dir.glob(File.join(@downloads, "*.crdownload")).none? }
    Zip::File.open(Dir.glob(File.join(@downloads, "*.zip")).sole) do |zip|
      assert_equal "Fridays only.", zip.read("maya-#{agent.id}/notes/dentist.md")
    end
  end
end
