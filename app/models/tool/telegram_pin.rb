# Pins a message in a Telegram chat as the agent's bot (TelegramBot): one it
# sent, by the id telegram_send answered. It acts in its own name in a group
# outside the install, as a send does, so it asks exactly as a send does
# (Tool::TelegramSend): every time, even where the install approves
# everything, unless its person answered "Always for this chat".
class Tool::TelegramPin < Tool
  description "Pin a message in a Telegram chat as your bot: one you sent, by the messageId telegram_send answered. " \
    "The bot must be allowed to pin there. The person approves every pin."
  argument :chat, :integer, description: "The chat's id, as telegram_send was given it."
  argument :message_id, :integer, description: "The message's id, as telegram_send answered it (messageId)."
  asks :approval, always: false, even_approving_everything: true
  always_with_recipients
  reaches_others
  effect :external
  # Pinning a pinned message again changes nothing.
  safe_to_repeat

  def permitted? = !!agent.telegram_bot&.usable?

  def recipients = [ "Telegram chat #{arguments["chat"].to_i}" ]

  def approval_title(arguments)
    chat = agent.telegram_bot&.chat_name(arguments["chat"])
    "Pin a Telegram message in #{chat || "chat #{arguments["chat"].to_i}"} as #{agent}?"
  end

  def always_label = "Always for this chat"

  def approval_note(_arguments)
    "Telegram pins ask every time, even where everything else is allowed. " \
      "Always for this chat covers #{recipients.sole} only; a pin in any other chat still asks."
  end

  def call(chat:, message_id:)
    agent.telegram_bot.pin(chat, message_id)
    { pinned: true, chat: chat, messageId: message_id }
  rescue DurableAssistants::Telegram::Unknown => error
    raise Refusal, "#{error.message.delete_suffix(".")}, so whether it was pinned is unknown. Pinning it again is harmless."
  rescue DurableAssistants::Telegram::Error, TelegramBot::SignInError => error
    raise Refusal, "#{error.message.delete_suffix(".")}, so nothing was pinned."
  end
end
