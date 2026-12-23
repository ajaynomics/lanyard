# A remote MCP server can claim a sending tool is read-only. Use an allowlist
# of connectors and operations we know, not names or flags from its listing.
# Gmail reads, drafts, labels, archives and moves to Trash, never sends, at the
# gallery's Gmail value; a grant to an agent stays at its search scope
# (GmailGrant::SEARCH_SCOPE). Calendar adds and changes events, and Drive finds,
# reads, makes, edits, renames and uploads files and makes folders, each at the
# gallery's scope. It never shares a file; it moves one into a folder, which
# shows it to that folder's people, only when the person approves, every time.
# Slack, with the install's Slack app alone, reads and sends as the person: each
# message asks her until she says Always, even one she asked for (Agent#allows?),
# and each new conversation counts against the daily limit (McpServer::Slack::Messages).
module McpServer::SelfServe
  extend ActiveSupport::Concern

  UNAVAILABLE = "This connector is not available in self-serve workspaces."
  DEEPWIKI = "https://mcp.deepwiki.com/mcp"
  TOOLS = {
    gmail: %w[ search_threads get_thread get_message get_attachment list_labels list_drafts get_draft create_draft update_draft
      archive_threads label_threads trash_threads ],
    imap: %w[ list_mailboxes search_headers ],
    calendar: %w[ list_calendars list_events get_event create_event update_event ],
    drive: %w[ search_files read_file list_permissions create_document edit_document rename_file upload_file list_folder create_folder move_file ],
    clio: %w[ search_matters get_matter search_contacts get_contact list_custom_fields search_documents get_document list_calendars list_calendar_entries ],
    slack: %w[ search_messages read_conversation list_conversations open_conversation get_user send_message schedule_message ],
    deepwiki: %w[ read_wiki_structure read_wiki_contents ask_question ]
  }.freeze
  # The only ones a self-serve owner connects anew. One connected before keeps working.
  CONNECTS = %i[ gmail calendar drive slack_web ].freeze
  OWN_APP = "Your own app isn't available in self-serve workspaces."

  included do
    before_validation :narrow_self_serve_scope, on: :create
    validate :connector_available_in_self_serve, on: :create
  end

  def unavailable_in_self_serve? = workspace&.self_serve? && !switch_off? && (self_serve_backend.nil? || (new_record? && !connects_anew?))

  def self_serve_oauth_scope
    return unless workspace&.self_serve?

    case self_serve_backend
    when :gmail then gmail_grant? ? McpServer::GmailGrant::SEARCH_SCOPE : McpServer.gallery_attributes(:gmail)[:oauth_scope]
    when :calendar, :drive then McpServer.gallery_attributes(self_serve_backend)[:oauth_scope]
    when :slack then McpServer.gallery_attributes(:slack_web)[:oauth_scope]
    end
  end

  # A refusal, not Unreachable: the connector itself is fine and keeps no problem.
  def ensure_self_serve_tool!(name)
    raise Tool::Refusal, UNAVAILABLE if workspace&.self_serve? && !self_serve_tool?(name)
  end

  private
    def narrow_self_serve_scope
      self.oauth_scope = self_serve_oauth_scope if self_serve_oauth_scope
    end

    def connector_available_in_self_serve
      errors.add(:base, UNAVAILABLE) if unavailable_in_self_serve?
      errors.add(:base, OWN_APP) if workspace&.self_serve? && client_id.present?
    end

    def connects_anew? = google.in?(CONNECTS) || (slack? && McpServer::SlackSignIn.app?)

    def self_serve_backend
      return if install || command?
      return google if google.in?(CONNECTS)
      return :imap if imap?
      return :clio if clio?
      return :slack if slack?
      :deepwiki if url == DEEPWIKI
    end

    def self_serve_tool?(name) = TOOLS.fetch(self_serve_backend, []).include?(name)
end
