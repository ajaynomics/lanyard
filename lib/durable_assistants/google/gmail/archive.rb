module DurableAssistants::Google
  # Archives threads: INBOX comes off, and nothing else changes.
  class Gmail::Archive < Gmail::ThreadChange
    NAME = "archive_threads"
    DONE = :archived
    VERB = "Archive"

    private
      def change(token, id) = modify(token, id, removeLabelIds: [ "INBOX" ])
  end
end
