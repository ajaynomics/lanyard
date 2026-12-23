# Slack through its Web API, signed in as the person with this install's one
# Slack app (apps: slack in config/connectors.yml; config/slack/app_manifest.yml),
# or one of their own, pasted. Its tokens are kept on the connector, encrypted,
# as any sign-in's are (McpServer::Authorization): her user token, a refresh
# token good once, renewed under McpServer::Renewal's claim, and her team and
# id. Its tools are McpServer::Slack's.
class McpServer::SlackSignIn
  Api = DurableAssistants::SlackOauth
  LASTS = MCP::Client::OAuth::Provider::DEFAULT_PENDING_AUTHORIZATION_MAX_AGE
  # The connector /setup makes: its gallery entry's own name, as the gallery's Connect gives it.
  NAME = "slack_web"

  # Whether this install has its whole Slack app, without which no sign-in finishes.
  def self.app? = DurableAssistants.config(:connectors, :apps, :slack).then { it.present? && it.values_at(:client_id, :client_secret).all?(&:present?) }

  # What /setup says of Slack in the workspace: :connected; :offered, only where this person's Connect
  # can work; or nil, and it says nothing. The name may be taken, by one switched off or a teammate's.
  def self.on_setup(workspace, person)
    return unless app?

    connectors = workspace.mcp_servers.global.to_a
    return :connected if connectors.any? { it.slack? && it.enabled? && it.signed_in? }
    named = connectors.find { it.name == NAME }
    :offered if named.nil? || (named.slack? && named.resumable_by?(person))
  end

  def initialize(server)
    @server = server
  end

  # The address of Slack's page that lets the app in, with a state only this
  # connector holds, used once (Connectors::CallbacksController). A sign-in that
  # works is kept until this one finishes: one left unfinished costs nothing.
  def sign_in_url
    client_id = client["client_id"]
    state = SecureRandom.urlsafe_base64(32)
    McpServer::Authorization.new(@server, signing_in: true).save_pending_authorization(state, { "created_at" => Time.current.to_i })
    Api.authorize_url(client_id: client_id, user_scope: @server.sign_in_scope.to_s.split.join(","), redirect_uri: McpServer.redirect_uri, state: state)
  end

  # Slack's redirect back: its code exchanged for her tokens, which are kept.
  # Of two callbacks with one state, only the first goes on.
  def finish_sign_in(params)
    authorization = McpServer::Authorization.new(@server)
    pending = authorization.delete_pending_authorization(params["state"].to_s)
    raise McpServer::Unreachable, "That sign-in was already used. Start again." unless pending
    raise McpServer::Unreachable, "That sign-in expired. Start again." unless (Time.current.to_i - pending["created_at"].to_i).between?(0, LASTS)
    raise McpServer::Unreachable, "Slack sent no code. Start again." if params["code"].blank?
    tokens = Api.exchange(client, code: params["code"].to_s, redirect_uri: McpServer.redirect_uri)
    McpServer.transaction do
      new = !@server.signed_in?
      authorization.save_tokens(tokens)
      @server.switched_off = new ? switch_off_older : []
    end
  rescue Api::Error => problem
    raise McpServer::Unreachable, "Could not sign in to #{@server.service}: #{problem.message}"
  end

  # The app's client ID and secret, read for this one use.
  def client
    app = McpServer::Authorization.new(@server).client_information or raise McpServer::Unreachable, "#{@server} has no Slack app to sign in with."
    app.slice("client_id", "client_secret")
  end

  private
    # Once this one works, the person's own older Slack (the gallery's slack) is switched off, so no agent has two:
    # every one of theirs in the workspace, or for a connection of one agent's own, that agent's. Never deleted:
    # it keeps its sign-in, and they may turn it back on. Without validations, as an earlier release may have made it.
    def switch_off_older
      older = @server.workspace.mcp_servers.where(user: @server.user, enabled: true)
      older = older.where(conversation: @server.conversation) if @server.conversation
      older.select { it.url == McpServer.gallery_attributes(:slack)[:url] }.each { it.update_attribute(:enabled, false) }
    end
end
