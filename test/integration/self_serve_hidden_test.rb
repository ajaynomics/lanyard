require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/passbolt_test_helper"

# A self-serve owner's pages are her account and her assistant's few sections (SettingsHelper#agent_sections):
# every other page, and what it posts, is not found for her (ApplicationController.hidden_in_self_serve).
class SelfServeHiddenTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include PassboltTestHelper

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the test reads the person it signed in
    @workspace = @agent.workspace
    @workspace.update!(self_serve: true)
    # Real records each page's own callbacks find, so its gate is the only thing that can say not found: a Sprite
    # (Computers::SizesController), a vault (MailAccountsController), a skill, one from GitHub (Skills::UpdatesController)
    # and a saved sign-in grant. The last test proves an ordinary owner gets past every one.
    install_fake_passbolt
    @agent.create_computer!(provider: "sprites", state: "on")
    @skill = @agent.skills.create!(name: "notes", description: "Notes.", body: "Keep them.")
    @github_skill = @agent.skills.create!(name: "trips", description: "Trips.", body: "Plan them.",
      github_repo: "acme/skills", github_path: "skills/trips", github_ref: "main", github_sha: "a" * 40)
    @grant = @agent.saved_sign_in_grants.create!(workspace: @workspace, grantor: @agent.user, vault_scope: "vault",
      vault_item_id: "item", saved_site_origin: "https://bank.example", item_name: "Bank")
  end
  teardown do
    remove_fake_passbolt
    remove_sidecar_settings
  end

  test "her assistant's sections she has no way to are not found, nor what they post" do
    states = [ @skill, @github_skill ].map(&:state)
    agent_sections.each do |verb, path, params|
      public_send(verb, path, params:)
      assert_response :not_found, "#{verb} #{path}"
    end
    assert_equal states, [ @skill, @github_skill ].map { it.reload.state }, "no skill was approved, rejected or updated"
    assert SavedSignInGrant.exists?(@grant.id), "the grant is still there" # tenancy-ok: proving the grant was not removed
  end

  test "her workspace's Helpers, and a list of workspaces or a new one, are not found" do
    workspaces = Workspace.count
    [
      [ :get, helpers_path ],
      [ :get, workspace_helpers_path(@workspace) ],
      [ :get, workspace_helpers_panel_path(@workspace) ],
      [ :get, workspaces_path ],
      [ :get, new_workspace_path ],
      [ :post, workspaces_path ]
    ].each do |verb, path|
      public_send(verb, path)
      assert_response :not_found, "#{verb} #{path}"
    end
    assert_equal workspaces, Workspace.count # tenancy-ok: proving no workspace was made
  end

  test "an ordinary owner's are found" do
    @workspace.update!(self_serve: false)
    [ agent_tools_path(@agent), agent_skills_path(@agent), agent_prompts_path(@agent), agent_routines_path(@agent),
      agent_helpers_path(@agent), helpers_path, workspace_helpers_path(@workspace), workspaces_path ].each do |path|
      get path
      assert_not_equal 404, response.status, path
    end
  end

  # Each section above reaches its own work for an ordinary owner, so its not found in the walk is her gate's alone.
  test "an ordinary owner gets past each of her hidden sections' own checks" do
    @workspace.update!(self_serve: false)
    agent_sections.each do |verb, path, params|
      public_send(verb, path, params:)
      assert_not_equal 404, response.status, "#{verb} #{path}"
    end
  end

  private
    # No params a page would act on, beyond what reaches it: nothing is fetched from GitHub or saved to the vault.
    def agent_sections
      agent = @agent
      [
        [ :get, agent_computer_path(agent) ],
        [ :patch, agent_computer_size_path(agent), { computer: { cpus: 0 } } ],
        [ :post, agent_github_skills_path(agent), { source: "not a skill" } ],
        [ :get, agent_helpers_path(agent) ],
        [ :get, agent_helpers_panel_path(agent) ],
        [ :get, agent_instructions_path(agent) ],
        [ :patch, agent_mail_account_path(agent), { mail_account: { address: "" } } ],
        [ :get, agent_prompts_path(agent) ],
        [ :get, agent_routines_path(agent) ],
        [ :delete, agent_saved_sign_in_grant_path(agent, @grant) ],
        [ :get, agent_skills_path(agent) ],
        [ :post, agent_skill_approval_path(agent, @skill), { digest: "stale" } ],
        [ :post, agent_skill_rejection_path(agent, @skill) ],
        [ :post, agent_skill_update_path(agent, @github_skill), { sha: "not-a-commit" } ],
        [ :get, agent_tools_path(agent) ]
      ]
    end
end
