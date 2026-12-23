# How a workspace's agents treat a call that asks for approval (#226): its
# owner's choice on its page, or, where they made none, the install's
# (APP__APPROVALS). Agent#allows? asks it; what
# asks even where everything is approved, and a person's "Always", are
# decided there, so no policy here reaches them.
class Workspace::ApprovalPolicy
  # What an owner may choose, as their page offers it, beside the install's
  # default. Nothing stricter than "others": an owner loosens their own
  # workspace or leaves it to the install, whose "ask" stays the strictest.
  CHOICES = {
    "others" => "Ask before what reaches other people",
    "everything" => "Approve everything"
  }.freeze

  # The install's own policies, which no workspace chooses.
  INSTALL_ONLY = {
    "allow" => "Allow everything",
    "ask" => "Ask before anything"
  }.freeze

  # A choice the workspace may no longer make (one saved before it was refused) counts as none.
  def self.of(workspace)
    choice = workspace.approval_policy
    new(choices_for(workspace).key?(choice) ? choice : install_default, self_serve: workspace.self_serve?,
      asks_new_recipients: workspace.asks_new_recipients?)
  end

  # What its owner may choose. Whoever signs up makes a self-serve workspace,
  # so its owner may not approve everything: what reaches other people still asks.
  def self.choices_for(workspace) = workspace.self_serve? ? CHOICES.except("everything") : CHOICES

  # The install's setting, which was the whole policy before workspaces chose.
  def self.install_default = DurableAssistants.config(:app, :approvals).presence || "ask"

  attr_reader :name

  def initialize(name, self_serve: false, asks_new_recipients: false)
    @name, @self_serve, @asks_new_recipients = name, self_serve, asks_new_recipients
  end

  # Whether a call of `tool` runs unasked under this policy alone. "allow" is
  # the install's APP__APPROVALS=allow, no workspace's choice: as "everything",
  # except what asks every time. "others" is "allow" except what reaches
  # another person or changes the agent itself (Tool.reaches_others,
  # Tool.changes_itself).
  # "ask", the install's by default, leaves every call to a person's "Always".
  #
  # Whatever the policy, in a self-serve workspace what its owner asked for
  # herself (Tool#owners_ask?) runs at once, sends included: she asked, so a
  # card would only ask her again. A stranger's ask still asks, and what asks
  # even where everything is approved, or every time, or is paid for, never
  # reaches here (Agent#allows?, Invocation#begin_work).
  #
  # First of all, where new recipients are asked about (Workspace#asks_new_recipients?),
  # a call that reaches one is left to a person's yes, whoever asked for it.
  def allows?(tool)
    return false if @asks_new_recipients && Workspace::NewRecipients.new(tool).any?
    return true if @self_serve && !tool.every_time? && tool.owners_ask?

    case name
    when "everything" then true
    when "allow" then !tool.every_time?
    when "others" then !tool.every_time? && !tool.reaches_others? && !tool.changes_itself?
    else false
    end
  end

  def everything? = name == "everything"
  def allow? = name == "allow"
  def others? = name == "others"

  def to_s = CHOICES.merge(INSTALL_ONLY).fetch(name)
end
