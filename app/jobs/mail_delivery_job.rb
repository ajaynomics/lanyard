# Action Mailer's own delivery job, with its arguments kept out of the log:
# they are what the mail says (ApplicationMailer.delivery_job).
class MailDeliveryJob < ActionMailer::MailDeliveryJob
  HELD_FOR = 3.days

  self.log_arguments = false

  # A workspace's own mail server whose saved sign-in can't be read now (the
  # vault down) is tried again, so a notice still arrives (AgentMailer#needs_you).
  retry_on Workspace::MailDomain::SignInError, wait: 5.minutes, attempts: 12
  # Mail we know didn't go is held and tried again (MailServer). Mail the server
  # may have taken, or refused for good, never is: it fails here, once.
  rescue_from(MailServer::NothingSent) { hold(it) }
  # A server that can't be reached is tried again soon first (GlitchTip 2484).
  retry_on(Net::OpenTimeout, MailServer::Blip, wait: :polynomially_longer, attempts: 5) { |job, error| job.hold(error) }

  # The job's id goes to the mailer as its Message-ID (ApplicationMailer), so a
  # mail tried again is the same mail, not a second one.
  def perform(*, params: nil, **)
    MailServer.held = @held_since
    super(*, params: { **params.to_h, delivery_job_id: job_id }, **)
  ensure
    MailServer.held = nil
  end

  def hold(error)
    @held_since ||= Time.current
    raise error if @held_since.before?(HELD_FOR.ago) || !error.is_a?(MailServer::NothingSent)
    retry_job wait_until: error.server.next_place(error)
  end

  def serialize = super.merge("held_since" => @held_since&.iso8601)

  def deserialize(job_data)
    super
    @held_since = job_data["held_since"]&.to_time
  end
end
