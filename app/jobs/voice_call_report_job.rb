class VoiceCallReportJob < ApplicationJob
  discard_on ActiveJob::DeserializationError
  retry_on DurableAssistants::PiDurable::Client::Error, wait: 5.seconds, attempts: 3

  def perform(report, recover_after: nil)
    return if report.posted_at || !report.captured_at || (recover_after && Time.current < recover_after)

    if !recover_after && !report.claimed_at && !report.settled_at
      # If this job dies, a recovery job can publish failure but cannot spend
      # the claim again. Establish that recovery before any model request.
      recover_at(report, Time.current + Agent::VoiceCall::Report::WINDOW + 1.second)
    end
    report.publish(recover: recover_after.present?)
    return unless recover_after && report.claimed_at && !report.settled_at

    recover_at(report, report.claimed_at + Agent::VoiceCall::Report::WINDOW + 1.second)
  end

  private
    def recover_at(report, time)
      self.class.set(wait_until: time).perform_later(report, recover_after: time)
    end
end
