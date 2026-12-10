# The agent's documents in the canvas, to find one by its title: newest
# first, deleted ones never among them. A title search reads one batch in
# that same order and goes on where it stopped (Tool::SearchesNewestFirst).
class Tool::ListDocuments < Tool
  include Tool::SearchesNewestFirst

  LIMIT = 100

  description "List the documents in the canvas, newest first: each one's document_id, title, when it last changed " \
    "and its size in characters. Optionally only those whose title contains some words."
  argument :title, :string, required: false, max_length: 200, description: "Words the title contains, in any case."
  argument :limit, :integer, required: false, minimum: 1, maximum: LIMIT, description: "How many at most: 20 unless said."
  argument :before, :string, required: false, max_length: 50, pattern: "^\\d+-\\d+$",
    description: "Go on with a title search where the last one stopped; it says what to pass."

  def call(title: nil, limit: 20, before: nil)
    documents = agent.documents.with_size
    if title.present?
      documents, more = search_newest_first(documents, title, limit:, before:, &:title)
    else
      documents = newest_first(documents).first(limit)
    end
    { documents: documents.map { { document_id: it.id, title: it.title, updated_at: it.updated_at.iso8601, size: it.size } }, more: }.compact
  end
end
