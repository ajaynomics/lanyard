class Tool::ForgetNote < Tool
  include Tool::DeletePreview

  description "Forget a saved note by key. The person approves it first."
  argument :key, :string, pattern: "^[A-Za-z0-9_.-]{1,64}$"
  asks :approval

  def preview
    note = agent.memory_lines.current.find_by(key: arguments["key"].to_s) if arguments["key"].present?
    unless note
      return Tool::DeletePreview.unavailable(title: nil, message: "Couldn’t read this note, so its details aren’t shown.")
    end

    Tool::DeletePreview.found(title: nil, fields: { "Name" => note.key, "Note" => Tool::DeletePreview.first_line(note.body) })
  end

  def call(key:)
    agent.memory_lines.current.exists?(key: key) or raise Refusal, "There is no note called #{key}."
    { forgotten: agent.memory_lines.forget(key).key }
  end
end
