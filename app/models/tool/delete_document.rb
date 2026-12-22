# Deletes a document in the canvas softly (Document::Deletable). A delete
# asks the person every time, never "Always", unless the workspace approves
# everything; the 30 days to restore it are for a mistake.
class Tool::DeleteDocument < Tool
  include Tool::DeletePreview

  FALLBACK_TITLE = "Delete this document?".freeze

  description "Delete a document in the canvas. It leaves every list and read at once; the person can restore it " \
    "from Recently deleted for 30 days, after which it is gone for good."
  argument :document_id, :integer, description: "The document, from list_documents or read_document."
  asks :approval, every_time: true

  def approval_title(_arguments) = invocation.preview&.dig("title") || FALLBACK_TITLE
  def self_serve_title(_arguments) = approval_title(_arguments)

  def preview
    document = agent.documents.find_by(id: arguments["document_id"]) if arguments["document_id"].present?
    unless document
      return Tool::DeletePreview.unavailable(title: FALLBACK_TITLE, message: "Couldn’t read this document, so its details aren’t shown.")
    end

    Tool::DeletePreview.found(
      title: Tool::DeletePreview.quoted("Delete", document.title, fallback: "Delete this document"),
      fields: { "Title" => document.title, "Type" => Document::KINDS.fetch(document.kind, document.kind),
        "Notes" => Tool::DeletePreview.first_line(document.body) }
    )
  end

  def call(document_id:)
    document = agent.documents.find(document_id)
    document.soft_delete(by: "agent")
    { document_id: document.id, title: document.title, restorable_until: document.purge_at.iso8601 }
  end
end
