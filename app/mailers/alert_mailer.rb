# Tells one address on the install's alert list (ALERTS__EMAILS) what needs
# a person.
class AlertMailer < ApplicationMailer
  # The platform's cap on awake computers is reached, so this conversation's
  # could not start (Conversation::Notifiable#tell_computers_full).
  def computers_full(conversation, to:)
    agent = conversation.agent
    url = conversation_page_url(conversation)
    mail(to: to, subject: "Computers are full on #{DurableAssistants.config(:app, :name)}") do
      it.text { render plain: "#{agent.name}, in #{agent.workspace}, could not start a computer: every one allowed is awake.\n" \
        "Its owner has been told. Raise the cap or wait for computers to sleep.\n\n#{url}\n" }
    end
  end

  # A Clio connector could not renew its sign-in (ClioTokenRefreshJob). Its
  # id alone: never a token or what Clio answered.
  def clio_renewal_failed(connector, to:)
    mail(to: to, subject: "Clio sign-in renewal failed") do
      it.text { render plain: "Clio sign-in renewal failed for connector #{connector.id}. Reconnect Clio.\n" }
    end
  end
end
