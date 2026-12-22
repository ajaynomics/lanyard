require "zip"

# The owner's copy of a workspace (WorkspaceExportJob): each assistant's
# instructions, threads, notes, documents and own calendar items as files in
# one zip, and the workspace's routed contacts (contacts.csv), kept for a day (EXPORT_LASTS). Only her words and her assistants'
# go in: never what a tool read, a key, a password or another workspace's.
# Its link (ExportsController) is signed for its owner, names this zip, and
# works while the zip is under a day old; a newer zip or a new owner ends it.
# Its blob is in no ReachableBlobs scope, so Active Storage's own links never
# serve it.
module Workspace::Exportable
  extend ActiveSupport::Concern

  EXPORT_LASTS = 24.hours

  included do
    has_one_attached :export
    generates_token_for(:export, expires_in: EXPORT_LASTS) { [ export_attachment&.blob_id, owner&.id ] }
  end

  class_methods do
    # The workspace a link names, for its owner alone while its zip is fresh; for anyone else, nothing.
    def find_export!(token, by:)
      workspace = find_by_token_for(:export, token) # tenancy-ok: the token names one workspace, checked against its owner here
      workspace&.owner == by && workspace.export_ready? ? workspace : raise(ActiveRecord::RecordNotFound)
    end
  end

  def export_ready? = export.attached? && export.created_at.after?(EXPORT_LASTS.ago)

  def export!
    Tempfile.create([ "export", ".zip" ], binmode: true) do |file|
      Zip::OutputStream.open(file.path) do |zip|
        export_files { |name, body| zip.put_next_entry(name); zip.write(body) }
      end
      export.attach(io: file, filename: "#{to_s.parameterize.presence || "workspace"}-export.zip", content_type: "application/zip")
    end
  end

  private
    def export_files(&)
      agents.includes(:documents, :conversations).find_each do |agent|
        folder = export_folder(agent)
        yield "#{folder}/instructions.md", agent.instructions.to_s
        agent.conversations.each { yield "#{folder}/threads/#{it.id}.md", thread_text(it) }
        agent.memory_lines.current.each { yield "#{folder}/notes/#{entry_name("#{it.key}.md", "note.md")}", it.body }
        agent.documents.each { yield "#{folder}/documents/#{it.id}-#{entry_name(it.filename, "document")}", it.body }
        calendar_files(agent, folder, &)
      end
      yield "contacts.csv", contacts_csv
    end

    # The outside people the owner routed to an assistant (Workspace::ContactRoute), one row each, with its
    # header even when there are none. Every field quoted, its quotes doubled, so a name can't split a row.
    def contacts_csv
      rows = contact_routes.includes(:agent).map do |route|
        [ route.to_s, route.agent.name, export_folder(route.agent), route.created_at.utc.iso8601 ].map { %("#{it.to_s.gsub('"', '""')}") }.join(",")
      end
      [ "contact,assistant,folder,routed_at", *rows ].map { "#{it}\n" }.join
    end

    def export_folder(agent) = "#{agent.name.parameterize.presence || "assistant"}-#{agent.id}"

    # One file's name from a name she gave, with its extension: never a
    # folder or "..", so it can't unzip outside its folder.
    def entry_name(name, fallback)
      base = File.basename(name.to_s.tr("\\", "/"))
      base.match?(%r{\A[./]*\z}) ? fallback : base
    end

    # Her words and her assistant's, not what a tool read: that may hold anything it saw.
    def thread_text(conversation)
      said = conversation.messages.where(role: %w[ user assistant summary ]).order(:entry_id, :id).map do |message|
        who = message.role == "user" ? message.sender.presence || message.author&.to_s || "You" : conversation.agent.name
        "**#{who}**, #{message.created_at.utc.iso8601}\n\n#{message.content}"
      end
      "# #{conversation}\n\n#{said.join("\n\n")}\n"
    end

    # Her own calendar's events and reminders, each as its server keeps it.
    # Linked calendars are someone else's, so they stay out.
    def calendar_files(agent, folder)
      return unless (caldav = agent.own_caldav)
      caldav.lists.select { it[:own] }.each do |list|
        list[:kinds].each do |kind|
          caldav.items(list[:list], kind).each { |id, _, calendar| yield "#{folder}/calendar/#{list[:list].parameterize}/#{id.to_s.tr("/\\", "-")}.ics", calendar.to_ical }
        end
      end
    rescue DurableAssistants::Caldav::Error => error
      Rails.error.report(error, handled: true, context: { workspace_id: id, agent_id: agent.id })
      yield "#{folder}/calendar/not-included.txt", "#{agent.name}’s calendar didn’t answer, so its items aren’t here. Ask for a new export to try again.\n"
    end
end
