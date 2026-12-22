require "test_helper"

# Each Google connector in the gallery (config/connectors.yml) asks for exactly
# the scopes in this table: a scope added or dropped there fails here, and
# every tool it offers is one Google allows at them (McpServer::Google.allowed?).
# Drive asks for all of Drive, so the person's files are hers to change.
class McpServer::GoogleScopesTest < ActiveSupport::TestCase
  NEEDS = {
    gmail: %w[ gmail.modify ],
    calendar: %w[ calendar.calendarlist.readonly calendar.events ],
    drive: %w[ drive ],
    chat: %w[ chat.spaces.readonly chat.messages.readonly chat.messages.create chat.messages.reactions.create ]
  }.freeze

  NEEDS.each do |kind, needs|
    test "the #{kind} connector asks for the scopes its tools use, and only those" do
      scope = McpServer.gallery_attributes(kind)[:oauth_scope]
      asked = scope.split.map { it.delete_prefix("https://www.googleapis.com/auth/") }

      assert_equal needs.sort, asked.sort
      offered = McpServer::Google.listing(kind).map(&:first)
      assert offered.all? { McpServer::Google.allowed?(kind, it, scope) }, "a tool Google would refuse at #{scope}"
    end
  end

  test "every Google connector in the gallery is in the table" do
    google = DurableAssistants.config(:connectors, :gallery).filter_map { |key, entry| key.to_sym if McpServer::Google.kind(entry[:url]) }
    assert_equal NEEDS.keys.sort, google.sort
  end
end
