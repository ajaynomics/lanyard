# The agent's saved notes, newest first. A search reads one batch in that
# same order and goes on where it stopped (Tool::SearchesNewestFirst).
class Tool::ListNotes < Tool
  include Tool::SearchesNewestFirst

  LIMIT = 50
  PREVIEW = 2_000

  description "List saved notes, newest first, optionally only those containing some words. " \
    "A long note shows its start, marked cut; pass its exact key to get it whole."
  argument :query, :string, required: false, max_length: 200,
    description: "Words the note's key or body contains, or a note's exact key to get it whole."
  argument :before, :string, required: false, max_length: 50, pattern: "^\\d+-\\d+$",
    description: "Go on with a search where the last one stopped; it says what to pass."

  # A note named exactly comes whole and first: an agent adds to a note by
  # reading it and saving it back, and remember_note replaces the whole body,
  # so a preview read back would cut the note short for good.
  def call(query: nil, before: nil)
    held = agent.memory_lines.current
    whole = held.find_by(key: query) if query.present?
    notes, limit = held.where.not(id: whole), LIMIT - (whole ? 1 : 0)
    if query.present?
      notes, more = search_newest_first(notes, query, limit:, before:) { [ it.key, it.body ] }
    else
      notes = newest_first(notes).first(limit)
    end
    { notes: [ (entry(whole, whole: true) if whole), *notes.map { entry(it) } ].compact, more: }.compact
  end

  private
    def entry(note, whole: false)
      listed = { key: note.key, body: note.body, updatedAt: note.updated_at.iso8601 }
      return listed if whole || note.body.length <= PREVIEW
      listed.merge(body: note.body[0, PREVIEW], length: note.body.length,
        cut: "Only the first #{PREVIEW} of #{note.body.length} characters. list_notes with its exact key gives it whole.")
    end
end
