# Whom a call reaches that nobody here has said yes to, by email, text, phone or
# invitation. Asked in one place, for every such tool (Workspace::ApprovalPolicy#allows?).
#
# Only a person's yes makes someone known, and to that tool alone: a call they
# allowed, by any of the workspace's agents, or an Always with them. Never that
# they wrote first, nor an earlier send nobody was asked about, which
# Workspace::OutboundContact counts too. The workspace's own people are never new.
class Workspace::NewRecipients
  # Concourse and Campfire keep their own rules, and a connector's sends ask every time.
  TOOLS = %w[ send_email send_text place_call calendar_save_event ].freeze
  # The arguments that name whom they reach.
  NAMED = %w[ to cc bcc number invite ].freeze

  def initialize(tool)
    @tool, @agent, @name = tool, tool.agent, tool.permission_name
  end

  def any? = @name.in?(TOOLS) && outside.any? && (outside - known).any?

  private
    def outside = @outside ||= contacts(@tool.recipients).reject { Conversation::AnswerBack.member?(@agent.workspace, it) }

    # Read from the calls as recorded, never from a calendar.
    def known
      allowed = @agent.workspace.invocations.where(tool_name: [ @name, "use_tool" ]).joins(:approval).where(approvals: { decision: "approve" })
      contacts(allowed.select { it.call_name == @name }.flat_map { it.call_arguments.values_at(*NAMED) }) |
        contacts(@agent.permissions.where(tool_name: @name).pluck(:recipient))
    end

    def contacts(values) = values.flatten.compact_blank.map { Workspace::Contact.normalize(it) || it.to_s.strip.downcase }.uniq
end
