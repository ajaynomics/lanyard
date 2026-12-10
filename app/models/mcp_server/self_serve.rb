# A remote MCP server can claim a sending tool is read-only. Use an allowlist
# of connectors and operations we know, not names or flags from its listing.
# Gmail reads and drafts, never sends, at the scopes of an agent's Gmail grant;
# Calendar adds and changes events at the gallery's scope; Drive only reads.
module McpServer::SelfServe
  extend ActiveSupport::Concern

  UNAVAILABLE = "This connector is not available in self-serve workspaces."
  DEEPWIKI = "https://mcp.deepwiki.com/mcp"
  TOOLS = {
    gmail: %w[ search_threads get_thread get_message get_attachment list_labels list_drafts get_draft create_draft update_draft ],
    imap: %w[ list_mailboxes search_headers ],
    calendar: %w[ list_calendars list_events get_event create_event update_event ],
    drive: %w[ search_files read_file list_permissions ],
    clio: %w[ search_matters get_matter search_contacts get_contact list_custom_fields search_documents get_document list_calendars list_calendar_entries ],
    deepwiki: %w[ read_wiki_structure read_wiki_contents ask_question ]
  }.freeze
  DRIVE_SCOPE = "https://www.googleapis.com/auth/drive.file"
  # The only ones a self-serve owner connects anew. One connected before keeps working.
  CONNECTS = %i[ gmail calendar drive ].freeze
  OWN_APP = "Your own app isn't available in self-serve workspaces."

  included do
    before_validation :narrow_self_serve_scope, on: :create
    validate :connector_available_in_self_serve, on: :create
  end

  def unavailable_in_self_serve? = workspace&.self_serve? && !switch_off? && (self_serve_backend.nil? || (new_record? && !google.in?(CONNECTS)))

  def self_serve_oauth_scope
    return unless workspace&.self_serve?

    case self_serve_backend
    when :gmail then McpServer::GmailGrant::SEARCH_SCOPE
    when :calendar then McpServer.gallery_attributes(:calendar)[:oauth_scope]
    when :drive then DRIVE_SCOPE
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

    def self_serve_backend
      return if install || command?
      return google if google.in?(%i[ gmail calendar drive ])
      return :imap if imap?
      return :clio if clio?
      :deepwiki if url == DEEPWIKI
    end

    def self_serve_tool?(name) = TOOLS.fetch(self_serve_backend, []).include?(name)
end
