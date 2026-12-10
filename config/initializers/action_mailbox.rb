# Routing a received mail (ActionMailbox::RoutingJob, Rails' own) that meets a
# deadlock is tried again, a few times and further apart each time: a deadlock
# is a moment's contention between writers, not a bad mail, and a mail whose
# routing fails is otherwise never routed again, so never reaches its agent.
Rails.application.config.to_prepare do
  # Prepared again on each reload in development, while Rails' own job class is not reloaded: declared once.
  next if ActionMailbox::RoutingJob.rescue_handlers.any? { |handler, _| handler == "ActiveRecord::Deadlocked" }

  ActionMailbox::RoutingJob.retry_on ActiveRecord::Deadlocked, wait: :polynomially_longer, attempts: 5
end
