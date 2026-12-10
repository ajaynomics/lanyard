# Messages, notes and Telegram posts are now written sealed (EncryptsContent).
# This seals the bodies written as plaintext before, each through its model's
# own type, so a sealed value reads back as the plaintext did. A value already
# sealed stays as it is. Run every ten minutes (config/recurring.yml), never
# from a migration: one enqueued at boot is taken by the old release's
# worker during a rollover, which has no such class. Deliberately global: it
# seals every agent's rows from before, and with none left a run reads one
# query a table and queues nothing.
#
# 500 rows to a transaction, then it enqueues itself for the next 500, so a
# large install is never locked for long; a run on the schedule meanwhile
# seals nothing twice. Until it finishes, both kinds of row read the same.
# It walks by id, so a row it cannot seal is passed once, not read forever.
#
# A message from before its list marks were kept (Message.content_metadata)
# was listed by SQL reading its words, which it no longer can once they are
# sealed, so it gets them in the same write, from its plaintext.
class SealContentBodiesJob < ApplicationJob
  BATCH = 500
  BODIES = { "Message" => %w[ content thinking calls sender ], "Note" => %w[ body ], "TelegramMessage" => %w[ sender text ] }.freeze

  def perform(model_name = BODIES.keys.first, after = 0)
    BODIES.keys.drop_while { it != model_name }.each do |name|
      rows = seal_batch(name.constantize, BODIES.fetch(name), after)
      return self.class.perform_later(name, rows.last.id) if rows.size == BATCH
      after = 0
    end
  end

  private
    # Read and written in one transaction, locked where the database can, so
    # a body the app saves meanwhile is not overwritten with the old one.
    def seal_batch(model, columns, after)
      model.transaction do
        model.where(id: (after + 1)..).where(unsealed(model, columns)).order(:id).limit(BATCH).lock.to_a.each { seal(it, columns) }
      end
    end

    # Rows with a body not yet sealed, or a message without its marks. A
    # sealed value starts as Rails' envelope does; seal checks each exactly.
    def unsealed(model, columns)
      conditions = columns.map { "CAST(#{it} AS TEXT) NOT LIKE '{\"p\":%'" }
      conditions += %w[ list_preview concourse_mail ].map { "#{it} IS NULL" } if model == Message
      conditions.join(" OR ")
    end

    def seal(row, columns)
      changes = columns.select { (stored = row.read_attribute_before_type_cast(it)) && !ActiveRecord::Encryption.encryptor.encrypted?(stored) }
        .index_with { row[it] }
      changes.merge!(row.content_metadata) if row.is_a?(Message) && (row.list_preview.nil? || row.concourse_mail.nil?)
      row.update_columns(changes) if changes.any?
    end
end
