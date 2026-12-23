# How a new conversation opens (conversations/_empty): the agent's greeting and
# three things to try, each the install's own when it gives them
# (APP__GREETING, APP__SUGGESTIONS), and whether to mention "/" commands
# (APP__COMMANDS_HINT). Where it can, it offers Gmail and Calendar too (connect_offer).
class Conversation::Opening
  GREETING = "Hi, I'm {{name}}. Tell me what you need, or pick one of these to start."
  SUGGESTIONS = [ "What can you do?", "Remember that my dentist is on Tuesday at 3pm", "What notes do you have?" ].freeze
  BROWSING = "Visit example.com and tell me what you see"
  CONNECT = { gmail: "Connect Gmail", calendar: "Connect Calendar" }.freeze
  CONNECT_MESSAGE = "Two things would help most: your Gmail and your calendar. With Gmail I can find, read and draft replies in " \
    "your inbox. With your calendar I can see when you're free and book around it."

  def initialize(agent, person: Current.user)
    @agent, @person = agent, person
  end

  def greeting = (setting(:greeting).presence || GREETING).gsub("{{name}}", @agent.to_s)

  # The install's own greeting, which stands alone, for home's card; GREETING points at the things to try, which
  # only the thread shows. Nil without one.
  def own_greeting = setting(:greeting).presence&.gsub("{{name}}", @agent.to_s)

  def suggestions = setting(:suggestions).presence || default_suggestions

  def commands_hint? = setting(:commands_hint) != false

  # Gmail and Calendar, each a gallery entry (config/connectors.yml), offered
  # where the install has their app, each until the workspace has it. Those left, or nil;
  # none to someone who signed up on the card, whom /setup has just asked (SetupsController).
  def connect_offer
    unconnected.presence unless SignUp.on? && @agent.workspace.self_serve?
  end

  # Of Gmail and Calendar, those the install can connect and the workspace hasn't: home's card says which.
  def unconnected = connects? ? CONNECT.except(*connected) : {}

  def connects?
    entries = CONNECT.keys.map { DurableAssistants.config(:connectors, :gallery, it) }
    entries.all? { it&.dig(:app) && McpServer.instance_app?(it[:app]) }
  end

  # Of Gmail and Calendar, those the workspace has, unless it is this person's own unfinished one,
  # whose sign-in Connect carries on: anyone else's holds the name. One on a thread never signed in
  # (Agent::GmailConnect makes hers off until she is) holds nothing: no list shows it, so it is offered.
  def connected
    @agent.workspace.mcp_servers.where(name: CONNECT.keys.map(&:to_s))
      .reject { it.resumable_by?(@person) || (it.conversation_id && it.signed_out?) }.map { it.name.to_sym }
  end

  private
    def setting(key) = DurableAssistants.config(:app, key)

    # An agent with a computer on is offered a look at a page in place of its notes.
    def default_suggestions
      SUGGESTIONS.dup.tap { it[2] = BROWSING if @agent.computer&.on? }
    end
end
