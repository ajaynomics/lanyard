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

  # A person is waiting on this agent's number, and ordering is off with no
  # spare left (Agent::PhonePool#take_spare_number): one is given by hand.
  # Its id alone.
  def number_needed(agent, to:)
    mail(to: to, subject: "Agent #{agent.id} needs a number assigned by hand") do
      it.text { render plain: "Agent #{agent.id} on #{DurableAssistants.config(:app, :name)} has a person waiting for its phone number: " \
        "ordering is off and no spare is left. Give it one of the account's numbers, ten digits, from the console:\n\n" \
        "  Agent.find(#{agent.id}).take_number_by_hand(\"NNNNNNNNNN\")\n" } # tenancy-ok: words for an admin to type in the console, not a query
    end
  end

  # The sweep ended an agent's run that stopped making progress
  # (Conversation#end_stalled). Who, where and its thread: never what was said.
  def stuck(conversation, to:)
    agent = conversation.agent
    mail(to: to, subject: "#{agent.name} got stuck on #{DurableAssistants.config(:app, :name)}") do
      it.text { render plain: "#{agent.name} (agent #{agent.id}), in #{agent.workspace}, stopped making progress in conversation #{conversation.id}, " \
        "so its run was ended. The thread says so.\n\n#{conversation_page_url(conversation)}\n" }
    end
  end

  # A Clio connector could not renew its sign-in (ClioTokenRefreshJob). Its
  # id alone: never a token or what Clio answered.
  def clio_renewal_failed(connector, to:)
    mail(to: to, subject: "Clio sign-in renewal failed") do
      it.text { render plain: "Clio sign-in renewal failed for connector #{connector.id}. Reconnect Clio.\n" }
    end
  end

  # Deleted agents' conversations have waited more than a week for the sidecar's next start, which deletes
  # them (ForgottenConversationsCheckJob, agent/forget.mjs). A count and a time alone.
  def forgetting_waits(waiting, since, to:)
    mail(to: to, subject: "Deleted conversations are waiting to be deleted") do
      it.text { render plain: "#{waiting} deleted #{"conversation".pluralize(waiting)} on #{DurableAssistants.config(:app, :name)} " \
        "#{waiting == 1 ? "has" : "have"} waited since #{since} for the sidecar to restart, which deletes them. Restart it.\n" }
    end
  end

  # A Sprite failed rebase even after retrying (Computer::SpriteRefresh), so it
  # may not start until rebased again. Its ids and Sprite name alone.
  def sprite_rebase_failed(computer, conversation, to:)
    sprite = "#{computer.name}-c#{conversation.durable_id}"
    mail(to: to, subject: "Sprite rebase failed for computer #{computer.id}") do
      it.text { render plain: "Sprite #{sprite} (computer #{computer.id}, conversation #{conversation.id}) failed to rebase onto #{Computer.current_image}.\n" \
        "It may not start until rebased again.\n" }
    end
  end
end
