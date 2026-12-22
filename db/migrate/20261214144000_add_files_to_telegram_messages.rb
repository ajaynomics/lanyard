# Raw Telegram file_ids for a post's attachments, in attachment order
# (TelegramMessage#files), so the agent sees only short tg-<id>-<index> handles
# that never trip high-entropy masking and Tool::TelegramFile resolves them
# server-side for its own bot. Additive column only; old rows keep [].
class AddFilesToTelegramMessages < ActiveRecord::Migration[8.2]
  def change
    add_column :telegram_messages, :files, :json, default: [], null: false
  end
end
