module DurableAssistants::Voipms
  # voip.ms didn't answer in time (Error.transport): a read asked again may
  # get its answer (ApprovalTextReplyJob, TextReceiveJob).
  class TimedOut < Error; end
end
