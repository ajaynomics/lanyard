# Tells the thread that asked for a call how it went (OutboundCall#report):
# when its transcript comes, and once more after OutboundCall::WAIT, when a
# call whose transcript never came has failed.
class OutboundCallReportJob < ApplicationJob
  queue_as :calls
  discard_on ActiveJob::DeserializationError
  retry_on DurableAssistants::PiDurable::Client::Error, wait: :polynomially_longer, attempts: 5

  def perform(outbound_call, give_up: false)
    outbound_call.give_up if give_up
    outbound_call.report
  end
end
