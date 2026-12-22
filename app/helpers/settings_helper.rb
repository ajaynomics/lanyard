# The settings' places and their words (layouts/settings): the sidebar, an
# agent's sections, the way back up on a phone, and a status as a word.
module SettingsHelper
  # The places Settings lists, in groups: the sidebar (settings/_nav), which is
  # the phone app's Settings tab, and /settings.json, from which a build
  # reading ios_v2 draws its own.
  # Each is [id, name, path]; the id names the icon.
  # A self-serve owner has one workspace, her account, so no Workspaces, Helpers or Usage; her assistant's
  # place is Your assistant.
  def settings_groups
    self_serve = Current.workspace.self_serve?
    [
      [ "Profile", [ [ "account", "You", settings_account_path ] ] ],
      # No Watch for a self-serve workspace: its install has no iPhone app to hand one a token (Settings::WatchesController).
      [ nil, [ [ "notifications", "Notifications", settings_notifications_path ],
        ([ "watch", "Apple Watch", settings_watches_path ] if watch?) ].compact ],
      [ nil, [
        # An admin's are the install's; anyone else's, the workspace's they own (Workspaces::CredentialsController).
        ([ "models", "Models", Current.admin? ? subscriptions_path : workspace_credentials_path(Current.workspace) ] if Current.admin? || Current.workspace.owner == Current.user),
        ([ "invitations", "Invitations", settings_invitations_path ] if Current.admin?),
        ([ "all_agents", "All assistants", admin_agents_path ] if Current.admin?),
        ([ "workspaces", "Workspaces", workspaces_path ] unless self_serve),
        # The workspace's the person used last, which each page names; a group's menu in the agents list opens another's.
        [ "connectors", "Connections", workspace_connectors_path(Current.workspace) ],
        ([ "workspaces", "Your account", workspace_path(Current.workspace) ] if self_serve),
        ([ "helpers", "Helpers", workspace_helpers_path(Current.workspace) ] unless self_serve),
        ([ "usage", "Usage", workspace_usage_path(Current.workspace) ] unless self_serve),
        ([ "wallet", "Wallet", settings_wallet_path ] if DurableAssistants::Link.configured?)
      ].compact ],
      [ self_serve ? "Your assistant" : "Agents", settings_workspace_agents.map { [ "agent", it.name, agent_page_path(it) ] } ]
    ]
  end

  def settings_workspace_agents
    @settings_workspace_agents ||= Current.workspace.agents.includes(:user).order(:name, :id).to_a
  end

  # Where the current person connects a subscription, API key or gateway for
  # this agent's workspace (matching the Models entry in settings_groups).
  def model_setup_path(agent)
    if Current.admin?
      subscriptions_path
    elsif agent.workspace.owner == Current.user
      workspace_credentials_path(agent.workspace)
    end
  end

  # Notifications on this phone as its page says them (settings/notifications),
  # for the phone app's Notifications row: On for a token this session posted,
  # unless the app has said since that iOS refuses them, as it does each time
  # it comes to the front (Push::Device#reported). With no token, Off once the
  # app last said iOS refused: then the refusal is the person's, not the
  # session's (Push::Attempt).
  def notifications_status
    @notifications_status ||=
      if !Push.native? then "Not available"
      elsif (device = Current.user.push_devices.this_session(session)) then device.refused? ? "Off" : "On"
      elsif Current.user.push_attempts.order(id: :desc).pick(:outcome) == "refused" then "Off"
      else "Not set up"
      end
  end

  # What a place's row says on its right in the phone app's Settings tab, as
  # the app's own screen said it there. A page can't ask WatchConnectivity
  # whether a Watch is paired, only whether one holds a token Rails would
  # take, so the Watch's row says signed in, not connected.
  def settings_value(id)
    case id
    when "notifications" then notifications_status
    when "watch" then Current.user.watches.active.exists? ? "Signed in" : "Not signed in"
    end
  end

  # Where a place's row goes in the phone app. Notifications iOS refused
  # can only be allowed again in the iPhone's Settings, which Hotwire Native
  # opens for an address on another host (SystemNavigationRouteDecisionHandler).
  def settings_native_path(id, path)
    id == "notifications" && notifications_status == "Off" ? "app-settings:" : path
  end

  # An agent's sections, in the order its settings list them. Computer and
  # Channels only where the install offers one; Helpers where the agent has
  # them, or had. No Tools in a self-serve workspace (Agents::ToolsController). A self-serve owner's assistant
  # has her page and How to reach her alone; the rest are not found for her.
  def agent_sections(agent)
    return [ [ "General", agent_page_path(agent) ], ([ "How to reach her", agent_section_path(agent, :channels) ] if channels?(agent)) ].compact if agent.workspace.self_serve?

    [
      [ "General", agent_page_path(agent) ],
      [ "Instructions", agent_section_path(agent, :instructions) ],
      [ "Tools", agent_section_path(agent, :tools) ],
      [ "Skills", agent_section_path(agent, :skills) ],
      [ "Commands", agent_section_path(agent, :prompts) ],
      [ "Routines", agent_section_path(agent, :routines) ],
      [ "Permissions", agent_section_path(agent, :permissions) ],
      # Its own model sign-ins and keys, for its workspace's owner alone (Agents::CredentialsController).
      ([ "Models", agent_section_path(agent, :credentials) ] if agent.workspace.owner == Current.user),
      ([ "Helpers", agent_section_path(agent, :helpers) ] if agent.capabilities.include?("subagents") || agent.helpers.exists?),
      ([ "Computer", agent_section_path(agent, :computer) ] if Computer.providers(agent).any? || agent.computer),
      ([ "Channels", agent_section_path(agent, :channels) ] if channels?(agent)),
      ([ "Concourse tasks", agent_section_path(agent, :peer_tasks) ] if agent.concourse_agents.any?)
    ].compact
  end

  def channels?(agent) = agent.workspace.agents_mail? || agent.carrier_configured? || DurableAssistants::Caldav.configured? ||
    DurableAssistants::Passbolt.configured?(agent) || DurableAssistants::Concourse.configured? || agent.campfire.configured? || gmail_inbox_settings?(agent)

  # The sections shown on a self-serve "How to reach her" page, joined with "and" and no serial comma; nil if none.
  def self_serve_channels_summary(email:, phone:, calendar:)
    shown = [ ("email address" if email), ("phone number" if phone), ("calendar" if calendar) ].compact
    "Her #{shown.to_sentence(two_words_connector: " and ", last_word_connector: " and ")}." if shown.any?
  end

  def gmail_inbox_settings?(agent) = Agent::GmailInbox.owner_at_sign_in?(agent, Current.user, Current.session&.email)

  # The open place, for aria-current: General is its own page alone; a
  # section is open on its pages under it too (a skill's form, still at
  # /agents/:id, as at its address). An agent's own connectors are part of its Tools.
  def settings_current?(path, exact: false)
    return path.end_with?("/tools") if controller_path == "conversations/connectors"
    # Any workspace's, or one of them: the sidebar's row is whichever the person used last.
    return path.end_with?("/#{controller_path}") if controller_path.in?(%w[ connectors helpers ])
    # A workspace's Models and Usage have rows of their own, so Workspaces, or a self-serve owner's Your account, is not open there too.
    return false if path.in?([ workspaces_path, workspace_path(Current.workspace) ]) && controller_path.in?(%w[ workspaces/credentials workspaces/usages ])
    here = @agent&.persisted? ? agent_address(request.path, @agent) : request.path
    here == path || (!exact && here.start_with?("#{path}/"))
  end

  # A path under an agent's /agents/:id, under its address instead (config/routes.rb): the same until it has one.
  def agent_address(path, agent) = path.sub(%r{\A#{Regexp.escape(agent_path(agent))}(?=[/?]|\z)}, agent_page_path(agent))

  # /settings itself: on a phone, the list and nothing else.
  def settings_index? = controller_path == "settings"

  # The header's way back, on a phone: one level up, as iOS goes. A wide
  # screen has no header; the sidebar's first row goes out (settings_out_path).
  def settings_back_links
    label, path = settings_up
    link_to(label, path, class: "app-header__back settings__up", data: { up: true })
  end

  # Whether Settings offers an Apple Watch, and so whether an agent's priority line names one (agents/show).
  def watch? = !Current.workspace.self_serve?

  # The sidebar's way out: to the open agent's thread, or the agents. A self-serve owner goes back home, her office,
  # where her card opened her assistant's page.
  def settings_out = Current.workspace.self_serve? || office_home? ? [ "‹ Your office", root_path ] : [ "‹ Agents", settings_out_path ]

  # Out of the settings: to the open agent's thread, or the agents.
  def settings_out_path = @agent&.conversation ? conversation_page_path(@agent.conversation) : conversations_path

  private
    def settings_up
      case controller_path
      when "settings" then [ "Your office", Current.workspace.self_serve? ? root_path : conversations_path ]
      when "agents/skills" then action_name == "index" ? [ @agent.name, agent_page_path(@agent) ] : [ "Skills", agent_section_path(@agent, :skills) ]
      when "agents/skills/updates" then [ @skill.name, agent_skill_path(@agent, @skill) ]
      when "agents/skills/approvals", "agents/skills/rejections", "agents/github_skills" then [ "Skills", agent_section_path(@agent, :skills) ]
      when "agents/prompts" then action_name == "index" ? [ @agent.name, agent_page_path(@agent) ] : [ "Commands", agent_section_path(@agent, :prompts) ]
      when "conversations/connectors" then @agent.workspace.self_serve? ? [ @agent.name, agent_page_path(@agent) ] : [ "Tools", agent_section_path(@agent, :tools) ]
      when %r{\Aagents/} then [ @agent.name, agent_page_path(@agent) ]
      when "connectors" then action_name == "show" ? [ "Connections", workspace_connectors_path(Current.workspace) ] : [ "Settings", settings_path ]
      else [ "Settings", settings_path ]
      end
    end

    def office_home? = controller_path == "agents" && @agent&.workspace&.self_serve?
end
