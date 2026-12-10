# Makes a new agent's own mailbox and calendar (Agent::Mailbox), out of the
# request, so a mail host that is down never stops an agent being made. A
# mailbox the mail host refused is not retried: the job fails, and says why.
# Her calendar may lag the mailbox it is made with, so it is asked again.
class AgentMailboxJob < ApplicationJob
  retry_on DurableAssistants::Caldav::Error, wait: :polynomially_longer, attempts: 5

  def perform(agent)
    Agent::Mailbox.new(agent).create
  end
end
