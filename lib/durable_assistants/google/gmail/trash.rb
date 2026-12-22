module DurableAssistants::Google
  # Moves threads to Trash, where Gmail keeps them 30 days and the person can
  # take them back. A delete, so it asks the person every time
  # (McpServer::Google::EVERY_TIME). Nothing here deletes mail for good.
  class Gmail::Trash < Gmail::ThreadChange
    NAME = "trash_threads"
    DONE = :trashed
    VERB = "Trash"

    private
      def change(token, id) = DurableAssistants::Google.request(token, :post, "#{GMAIL}/threads/#{id}/trash")
  end
end
