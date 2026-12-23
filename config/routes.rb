Rails.application.routes.draw do
  # These exact outside routes reject other hosts, instead of carrying a
  # one-use form or Google response through the install's alias redirects.
  resource :google_account_start, only: %i[ show create ], format: false
  get "connectors/callback", to: "google_account_starts#callback", format: false, as: nil,
    constraints: ->(request) { GoogleAccountStart.callback_state?(request.query_parameters["state"]) }

  # Another name for the app (APP__REDIRECTS) serves nothing but a redirect to
  # its own address, before sign-in or anything else answers.
  constraints(->(request) { DurableAssistants.redirect_hosts.include?(request.host) }) do
    match "(*path)", via: :all, format: false,
      to: redirect(status: 302) { |_params, request| "#{DurableAssistants.config(:app, :url).to_s.delete_suffix("/")}#{request.fullpath}" }
  end

  # The phone app's first tab starts at "/" (PathConfiguration::TABS, and every build before it): there, still the list,
  # signed out too, so it gets 401 and opens its sign-in sheet instead of the site's home page.
  get "/", to: "conversations#index", as: nil, constraints: ->(request) { request.user_agent.to_s.match?(/(Turbo|Hotwire) Native/) }
  # What crawlers may fetch, and whether the site may be indexed (APP__INDEXABLE_SITE).
  get "robots.txt", to: "robots#show", format: false, defaults: { format: :text }, as: :robots
  # The install's own site (config/routes/site.rb): its pages, prices, Terms and Privacy.
  # Its home page comes after the phone app's root and before web root, as it answers "/" for a signed-out browser.
  draw(:site)
  # Anyone else signed in: their assistants, a card each. Their threads are /conversations.
  root "home#show"

  get "sign_in", to: "sessions#new", as: :sign_in
  # OmniAuth's middleware answers this POST; the route only names the path.
  post "auth/ajent", as: :ajent_auth, to: ->(_env) { [ 404, {}, [] ] }
  get "auth/ajent/callback", to: "sessions#create"
  get "auth/failure", to: "sessions#failure"
  delete "sign_out", to: "sessions#destroy", as: :sign_out
  # The phone app's sign-in: begun in its browser sheet, finished in its web view (NativeSignIn).
  resource :native_sign_in, only: %i[ new create ]
  resource :native_sign_out, only: %i[ new show ]
  # The person's username: claimed on the way in from sign-in, changed later from Settings (You).
  resource :username, only: %i[ edit update ]
  resource :mobile, only: %i[ edit update ]
  # After signing up (the sign-up card sends people here): their first agent, and Gmail and Calendar to connect.
  get "setup", to: "setups#show", as: :setup
  # Where an install has it (APP__SIGN_UP_CARD), signing up on one card instead of the username page.
  resource :sign_up, only: %i[ edit update ]
  resource :development_session, only: :create if Rails.env.development?
  get "rails/components", to: "components#show", as: :components if Rails.env.local?

  # Settings, as a Mac's System Settings: you, notifications, Apple Watch,
  # the models, the connectors, then each agent's sections, every one an
  # existing or nested resource rendered in the settings layout. /settings
  # itself is the list a phone starts from; as JSON, the phone app's Settings
  # tab draws its rows from it.
  # Workspaces: Settings lists the person's own and shared ones; a person
  # makes a shared one, and renames any they are in, their own too. Its page
  # lists its people. The one a person used last (Current.workspace), where New
  # agent starts, is one they belong to. Only its owner invites, removes and cancels, and hands it to
  # a member (their membership's ownership); a member leaves.
  # Its Usage is every member's to see; whose account pays, its owner's to choose.
  # Its owner routes outside contacts to its agents; each member may choose
  # the one agent that alone contacts them.
  # Every workspace the person is in on one page: what needs them or is
  # broken, each a link to where it is dealt with. Before the resources, so
  # "overview" is not read as a workspace's id.
  namespace :workspaces do
    resource :overview, only: :show
  end

  resources :workspaces, only: %i[ index show new create edit update destroy ] do
    # Its connectors and helpers, from its group's menu in the agents list: the address says whose they are.
    resources :connectors, only: :index
    resources :helpers, only: :index
    # The Helpers panel alone, which its page fetches when a broadcast says it changed (ListedInHelpersPanel).
    resource :helpers_panel, only: :show
    resources :agents, only: [] do
      resource :notification_preference, only: :update, controller: "agents/notification_preferences"
    end
    scope module: :workspaces do
      resources :memberships, only: %i[ update destroy ] do
        resource :ownership, only: :create
      end
      resources :invitations, only: %i[ create destroy ]
      resources :agent_setups, only: %i[ index show new create ] do
        resource :execution, only: :create, module: :agent_setups
        resource :revocation, only: :create, module: :agent_setups
        resource :undo, only: :create, module: :agent_setups
      end
      # The size its agents' Sprites are made with, set by its owner.
      resource :computer_size, only: :update
      resource :usage, only: :show
      resource :payer, only: :update
      # Which of its agents' calls ask a person first, chosen by its owner.
      resource :approval_policy, only: :update
      resource :tool_switches, only: :update
      # Its own vault user and install connector keys, for its owner alone; members see only whether each is set.
      resource :vault_user, only: %i[ edit update destroy ]
      resources :install_connectors, only: %i[ edit update destroy ]
      # Its Concourse home network and its own Campfire, for its owner alone.
      resource :concourse_network, only: :update
      resource :campfire, only: %i[ update destroy ]
      # Its own voip.ms account, named by its owner alone as a vault entry.
      resource :voipms_account, only: %i[ update destroy ]
      resources :contact_routes, only: %i[ create destroy ]
      resource :sole_contact, only: :update
      # Its own name and colour on its people's pages, set by its owner (Brand).
      resource :brand, only: :update
      # Its shared instructions, which every agent of it follows: its owner
      # changes them, and accepts or declines what a member proposes.
      resource :instructions, only: :update
      resources :instruction_revisions, only: :index, controller: "/instruction_restorations" do
        resource :restoration, only: %i[ new create ], controller: "/instruction_restorations"
      end
      resources :proposals, only: %i[ create destroy ] do
        resource :acceptance, only: :create, module: :proposals
      end
      # Its own model sign-ins and keys (Credential), used before the install's, for its owner alone.
      resources :credentials, only: %i[ index create destroy ] do
        post :refresh, on: :member
      end
      # Its owner's export of its assistants' data (Workspace::Exportable), for her alone.
      resource :export, only: :create
    end
  end

  # For the install's admins only: every workspace's agents, newest first, and
  # one's thread and status, read-only, each opening recorded (Agent::AdminView).
  namespace :admin do
    resources :agents, only: %i[ index show ] do
      # An admin opens one with a reason in the body (Admin::Agents::ViewsController).
      resources :views, only: %i[ create show ], module: :agents
    end
    # Who an access list turned away (WaitlistEntry).
    resource :waitlist, only: :show
    resources :waitlist_entries, only: [] do
      resource :admission, only: :create, module: :waitlist_entries
    end
  end

  resource :settings, only: :show
  namespace :settings do
    resource :instruction_approval, only: :update
    resource :account, only: %i[ show update ]
    # Notifications on this device, and which kinds the person wants.
    resource :notifications, only: %i[ show update ]
    # The person's Apple Watches, each revoked at /watches/:id.
    resources :watches, only: :index
    # Invitations to every shared workspace waiting for an admin's yes before
    # the install emails them; an admin approves or declines each.
    resources :invitations, only: %i[ index destroy ] do
      resource :approval, only: :create, module: :invitations
    end
    # Their own Link wallet, for payments by one-time card: connecting starts
    # Link's device sign-in, and updating says the person entered its phrase.
    resource :wallet, only: %i[ show create update destroy ]
    # The person's mobile for approvals by text: a code to confirm it, and forgetting it.
    resource :approval_phone, only: %i[ create update destroy ]
  end
  # Notifications on this browser, turned on in Settings (Notifications), and the person's other devices.
  namespace :push do
    resources :subscriptions, only: %i[ create destroy ] do
      resource :test, only: :create, module: :subscriptions
    end
    # The phone app's notifications (Apple's push service), by the token iOS gave it. Forgetting one is
    # Sign out's (its token in the body): a token in a path would be in the log.
    resources :devices, only: :create
    # What became of a Turn on in the phone app, or why iOS gave it no token (Push::Attempt).
    resources :attempts, only: :create
  end
  # A token for the phone to hand its Watch, and revoking one from Settings (Apple Watch).
  resources :watches, only: %i[ create destroy ]
  # The helpers every agent of the person's has working, then those that ended
  # lately; each agent's own are under it (agents/helpers).
  resources :helpers, only: :index
  # Every card waiting on the person, across their agents (the phone app's Needs you), each opened to answer.
  resources :approvals, only: %i[ index show ]
  # What the phone's Share sheet hands the installed app (the manifest's share_target), then "Share with…".
  resources :shares, only: %i[ create show ]

  # An agent's own page is its settings' General section.
  # The address a new agent would get, shown as its name is typed.
  namespace :agents do
    resource :address, only: :show
  end
  resources :agents, only: %i[ new create show update destroy ] do
    scope module: "agents" do
      # Paused (create) and resumed (destroy) by the person.
      resource :pause, only: %i[ create destroy ]
      # Her calendar on home's card, in a frame of its own (Agent::Agenda).
      resource :calendar, only: :show
      # Moved to another of the person's workspaces, by its workspace's owner (Agent::Movable).
      resource :move, only: %i[ new create ]
      # Its owner assigns it to one person (Agent::Assignable).
      resource :assignment, only: %i[ create destroy ]
      # The person it is assigned to makes it theirs (Agent::Assignable#take).
      resource :ownership, only: :create
      resource :reporting, only: %i[ edit update ], controller: :reporting
      resource :instructions, only: %i[ show update ]
      resources :instruction_revisions, only: :index, controller: "/instruction_restorations" do
        resource :restoration, only: %i[ new create ], controller: "/instruction_restorations"
      end
      # One switch per tool, for this agent alone, by the name it declares.
      resources :tools, only: %i[ index update ], param: :name, constraints: { name: %r{[^/]+} }, format: false
      # Its own model sign-ins and keys (Credential), used before its workspace's, for its workspace's owner alone.
      resources :credentials, only: %i[ index create destroy ] do
        post :refresh, on: :member
      end
      # One of the person's connectors, core for this agent or looked up, by its id.
      resources :core_connectors, only: :update
      # A skill is a folder: uploaded, or installed from GitHub and pinned to
      # a commit. One with programs waits for a person's review.
      resources :skills do
        scope module: "skills" do
          resource :approval, only: :create
          resource :rejection, only: :create
          resource :update, only: %i[ show create ]
        end
      end
      resources :github_skills, only: :create
      # Commands: the saved prompts.
      resources :prompts, except: :show
      resources :routines, only: %i[ index update destroy ]
      resources :permissions, only: %i[ index destroy ]
      resources :saved_sign_in_grants, only: :destroy
      resource :computer, only: %i[ show update ] do
        # Over SSH: the person's key, and trusting the machine's host key.
        resource :host_key, only: %i[ show create ], module: "computers"
        # A Sprite's own size, over its workspace's, set by the workspace's owner.
        resource :size, only: :update, module: "computers"
      end
      # Email, phone, Concourse and Campfire.
      resource :channels, only: :show
      resource :gmail_inbox, only: :update
      resource :phone_number, only: :update
      # Its address, changed by its workspace's owner alone.
      resource :email_address, only: :update
      resource :calendar_account, only: :update
      # Her calendar on her owner's phone: her mailbox's password shown once, and a new feed link.
      resource :calendar_password, only: :create
      resource :calendar_feed, only: :update
      resource :linked_calendar, only: %i[ update destroy ]
      # Its own mail account and forced Bcc, for the workspace's owner alone.
      resource :mail_account, only: %i[ update destroy ]
      resource :calendar_server, only: %i[ update destroy ]
      # Mailboxes and calendar servers it only reads, such as a colleague's, for the workspace's owner alone.
      resources :mailboxes, only: %i[ create destroy ]
      resources :read_only_calendars, only: %i[ create destroy ]
      # Whether its cards are priority notifications, for the workspace's owner alone.
      resource :priority_notifications, only: :update
      # Joining Concourse goes to its page and back to /concourse/callback;
      # disconnecting retires the agent there. One outside the workspace's home
      # network, a bridge, speaks once the workspace's owner approves it.
      resource :concourse_join, only: %i[ new create ]
      resources :concourse_agents, only: :destroy do
        resource :bridge_approval, only: :create, module: "concourse_agents"
      end
      # Its Concourse tasks still open, both ways.
      resources :peer_tasks, only: :index, path: "tasks"
      # Its helpers working in the background, then those that ended lately.
      resources :helpers, only: :index
      # Their panel alone, which its page fetches when a broadcast says it changed (ListedInHelpersPanel).
      resource :helpers_panel, only: :show
      resource :campfire_bot, only: %i[ create update destroy ] do
        resource :token, only: :create, module: "campfire_bots"
      end
      resource :telegram_bot, only: %i[ update destroy ]
    end
  end
  resources :conversations, only: %i[ index show ] do
    resources :messages, only: :index, module: "conversations"
    resource :sweep, only: :show, module: "conversations"
    # A reply read as it arrived, on the open thread (reading_controller).
    resource :reading, only: :create, module: "conversations"
    resources :submissions, only: :create
    # A message waiting for the agent: made a steer or a follow-up, moved, or taken back.
    resources :queued_messages, only: %i[ update destroy ], module: "conversations" do
      resource :position, only: :update, module: "queued_messages"
    end
    # A message held while the agent is paused, dropped.
    resources :held_messages, only: :destroy, module: "conversations"
    resources :cancellations, only: :create
    # A helper's own thread, Cancel while it works, and a person's words for it.
    resources :helpers, only: %i[ show destroy ], module: "conversations" do
      resources :messages, only: :create, module: "helpers"
    end
    # A workflow's run as its line in the thread draws it, which the thread fetches when a broadcast says it
    # moved (Workflow::Run#show); and a person's Cancel for it, every step of it.
    resources :workflow_runs, only: %i[ show destroy ], module: "conversations"
    # A person's Revoke for a link an agent made for someone outside (SignInLink).
    resources :sign_in_links, only: :destroy, module: "conversations"
    resources :compactions, only: :create, module: "conversations"
    resource :export, only: :show, module: "conversations"
    resource :archive, only: %i[ create destroy ], module: "conversations"
    # The page and, at the same address, the websocket it opens.
    resource :screen, only: :show, module: "conversations"
    # One-time links to it, for someone not signed in here (ScreenPass).
    resources :screen_passes, only: %i[ create destroy ], module: "conversations"
    # The conversation's own connectors and the person's, as this conversation uses them.
    resources :connectors, only: :index, module: "conversations"
    # The canvas: the agent's documents, listed, made and opened beside its
    # thread. A person's save, restoring an old version, downloading and
    # deleting are each a resource; a deleted document is restored from
    # Recently deleted until it is purged (Document::Deletable).
    resources :documents, only: %i[ index show new create update ], module: "conversations" do
      scope module: "documents" do
        resources :versions, only: :index
        resources :restorations, only: :create
        # The document as it reads, which a page showing it fetches when a new version lands (Document::Version#show).
        resource :view, only: :show
        resource :download, only: :show
        resource :deletion, only: :create
      end
    end
    resources :deleted_documents, only: :index, module: "conversations" do
      scope module: "deleted_documents" do
        resource :restoration, only: :create
      end
    end
    # A tool call's card in the thread, which an open page fetches when a broadcast says it changed (Invocation#show).
    resources :invocations, only: :show, module: "conversations" do
      scope module: "invocations" do
        resource :approval, only: %i[ show create ]
        resource :answer, only: :create
        resource :location_request, only: %i[ create update destroy ]
        resource :sign_in, only: :create
        # Taking a payment back, before or after Link approved it (PaymentRequest#cancel!).
        resource :payment, only: :destroy
        # A person saying whether a text still unknown went (Dispatch#close).
        resource :dispatch, only: :update
      end
    end
  end

  # Connectors (MCP servers): the person's own, for every conversation, and each
  # conversation's (conversation_id); one sign-in for both. The services' sign-in
  # pages send the person back to the one fixed callback address.
  get "connectors/callback", to: "connectors/callbacks#show", as: :connectors_callback
  get "connectors/client", to: "connectors/clients#show", as: :connectors_client, defaults: { format: :json }
  # Concourse sends the person back here after they approve or cancel a join.
  get "concourse/callback", to: "concourse_callbacks#show", as: :concourse_callback
  resources :connectors, only: %i[ index show create update destroy ] do
    scope module: "connectors" do
      resource :sign_in, only: %i[ create destroy ]
      resource :refresh, only: :create
      resource :client_secret_setup, only: :create
      resource :google_account_start, only: :create
      resources :gmail_reply_grants, only: %i[ create destroy ]
      # One switch per tool, for every agent, by the name the server lists it under.
      resources :tools, only: :update, param: :name, constraints: { name: %r{[^/]+} }, format: false
    end
  end
  resource :mcp_client_secret_setup, only: %i[ show create ], format: false
  # One Google sign-in for Gmail, Calendar and Drive, back at connectors/callback (McpServer::GoogleBundle).
  resource :google_bundle_sign_in, only: :create, module: "connectors"
  # One of the install's connectors (wiki, CRM) turned on in the workspace, by name.
  resources :office_connectors, only: :create
  # Her welcome email's link to connect her Gmail, with no sign-in to the app (Agent::GmailConnect).
  get "connect/google/:token", to: "connect_google_links#show", as: :connect_google_link
  post "connect/google/:token", to: "connect_google_links#create"
  # A link an agent sends her owner to connect a service or attach a computer (Tool::LinkToConnect).
  get "connect/:service/:token", to: "connect_links#show", as: :connect_link, constraints: { service: /[a-z0-9_]+/ }

  # Connecting the agents' subscriptions (Claude, ChatGPT), once each, by an
  # admitted person, and the Claude API key beside them
  # (/subscriptions/anthropic-api/key). The Claude-only console's address
  # still leads here.
  # From the same console, an admin lends the install's Claude sign-in to a
  # workspace or one agent, and puts a workspace on the AI gateway's models
  # alone (AiGateway). Before the subscriptions, so neither is read as one.
  namespace :subscriptions do
    resource :lending, only: %i[ create destroy ]
    resources :gateway_workspaces, only: %i[ create destroy ]
  end
  resources :subscriptions, only: %i[ index destroy ], param: :provider do
    resource :login, only: %i[ create update ], module: "subscriptions"
    resource :key, only: %i[ update destroy ], module: "subscriptions"
  end
  get "claude_subscription", to: redirect("/subscriptions")

  # The sidecar's private callbacks: bearer-token transport, no CSRF. The
  # sidecar calls these addresses, so the path stays /agent/ whatever the module is called.
  # Campfire posts each message for an agent's bot here; the token admits it.
  post "campfire/:token", to: "campfire_webhooks#create", as: :campfire_webhook
  post "telegram/:id", to: "telegram_webhooks#create", as: :telegram_webhook
  # voip.ms's SMS URL callback, a GET.
  get "sms/:token", to: "text_webhooks#create", as: :text_webhook
  # Telnyx's signed text events.
  post "telnyx/texts", to: "telnyx_texts#create", format: false
  # Telnyx's signed TeXML voicemail call, hangup action, and recording callbacks.
  post "telnyx/calls", to: "telnyx/calls#create", as: :telnyx_calls, format: false
  post "telnyx/calls/hangup", to: "telnyx/calls#hangup", as: :telnyx_calls_hangup, format: false
  post "telnyx/recordings", to: "telnyx/recordings#create", as: :telnyx_recordings, format: false
  # An agent's read-only calendar, for a phone to subscribe to: the link's token is the whole claim.
  get "calendars/:token.ics", to: "calendar_feeds#show", as: :calendar_feed, format: false
  # The voice gateway posts a placed call's transcript here, with the call trigger's bearer.
  post "voice/calls/:key/transcript", to: "voice_call_transcripts#create", as: :voice_call_transcript, format: false
  # Its audio, from the bridge, once (VoiceCallRecordingsController); played back by its workspace's owner alone.
  post "voice/calls/:key/recording", to: "voice_call_recordings#create", as: :voice_call_recording, format: false
  resources :outbound_calls, only: [] do
    resource :recording, only: :show, module: :outbound_calls, format: false
    resource :player, only: :show, module: :outbound_calls, format: false
  end
  post "concourse/:id/push", to: "concourse_pushes#create", as: :concourse_push
  post "voice/webhooks", to: "voice_webhooks#create", format: false

  namespace :sidecar, path: "agent" do
    resources :accesses, only: :create
    resources :invocations, only: :create
    resources :frames, only: :create
    resources :syncs, only: :create
    resources :sign_ins, only: :create
    resources :cards, only: :create
    resources :files, only: :create
    resources :uploads, only: :create
    resources :helpers, only: :create
    resources :sprite_images, only: :create
    resources :errors, only: :create
  end

  # Reveal health status on /up that returns 200 if the app boots with no exceptions, otherwise 500.
  get "up" => "rails/health#show", as: :rails_health_check
  resources :pages, path: "p", only: :show, param: :token do
    post :responses, on: :member, action: :respond
  end
  # An export's link, signed for its workspace's owner for a day: its page, and its Download.
  resources :exports, only: :show do
    resource :download, only: :create, module: :exports
  end
  # A one-time link to a conversation's screen, opened without a sign-in
  # (ScreenPass): its page, its button's claim, and its visitor's Done.
  resources :screen_passes, only: %i[ show destroy ], param: :token
  post "screen_passes/:token", to: "screen_passes#claim", as: nil
  # A link to a conversation's screen its agent sent its owner, for them signed in (Tool::ScreenLink),
  # at /s/ to be short enough to text. A route, so no username can be "s" (User#username_clear_of_routes).
  resources :screen_links, path: "s", only: :show, param: :token

  # A one-time link for someone outside to fill one empty saved sign-in,
  # opened without a sign-in (SignInLink): the form, and its one submit.
  resources :sign_in_links, only: :show, param: :token do
    resource :fill, only: :create, module: "sign_in_links"
  end

  get "manifest" => "rails/pwa#manifest", as: :pwa_manifest
  get "service-worker" => "rails/pwa#service_worker", as: :pwa_service_worker

  # The icon, in the accent: /icons/app.png and the rest (Icon::VARIANTS), and
  # the two addresses browsers and iPhones ask for without being told.
  resources :icons, only: :show, constraints: { id: Regexp.union(Icon::VARIANTS.keys), format: /png|svg|ico/ }
  get "favicon.ico" => "icons#show", defaults: { id: "favicon", format: "ico" }
  get "apple-touch-icon.png" => "icons#show", defaults: { id: "apple-touch", format: "png" }

  # A Hotwire Native app's path configuration (PathConfiguration): which screens open as a sheet.
  resources :configurations, only: :show, constraints: { id: Regexp.union(PathConfiguration::VERSIONS.keys) }, defaults: { format: :json }

  # An agent's own page at its person's username and its handle (Agent#handle). Last, so no page above is read as a
  # username; a username is never one of their names (User#username_clear_of_routes).
  get ":username/agents/:handle", to: "agents#show", as: :user_agent, format: false,
    constraints: { username: /[a-z0-9-]+/, handle: /[a-z0-9_-]+/ }
  # Wherever its page is linked: there, or at /agents/:id until its person has a username.
  direct(:agent_page) { |agent| agent.handle? && agent.user.username ? route_for(:user_agent, agent.user.username, agent.handle) : route_for(:agent, agent) }
  # Its settings' sections under it, /maya/agents/ada/tools; their forms still post to /agents/:id.
  scope ":username/agents/:handle", module: :agents, as: :user_agent, format: false,
    constraints: { username: /[a-z0-9-]+/, handle: /[a-z0-9_-]+/ } do
    resource :instructions, :computer, :channels, only: :show
    resources :tools, :skills, :prompts, :routines, :permissions, :credentials, :helpers, only: :index
    resources :peer_tasks, only: :index, path: "tasks"
  end
  # A section's page, agent_section_path(agent, :tools): wherever its agent's page is.
  direct(:agent_section) do |agent, section, options = {}|
    agent.handle? && agent.user.username ? route_for(:"user_agent_#{section}", agent.user.username, agent.handle, options) : route_for(:"agent_#{section}", agent, options)
  end
  # Its thread at its person's username and its handle, /maya/ada; after its settings, so /maya/agents/ada stays them.
  get ":username/:handle", to: "conversations#show", as: :user_thread, format: false,
    constraints: { username: /[a-z0-9-]+/, handle: /[a-z0-9_-]+/ }
  # Wherever a conversation's page is linked: its agent's thread there, a branch or helper at /conversations/:id.
  # A hash, not route_for, so a path needs no host (a notice's link, written by a model).
  direct(:conversation_page) do |conversation, options = {}|
    agent = conversation.agent unless conversation.parent_id
    address = agent&.handle? && agent.user.username ? { username: agent.user.username, handle: agent.handle } : { id: conversation.id }
    { controller: "/conversations", action: "show", **address, **options }
  end
end
