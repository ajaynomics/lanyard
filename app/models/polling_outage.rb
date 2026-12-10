# A job that polls runs again shortly by itself, so one failure to reach the
# other side (a deploy restarting it, a network blip) is no news: it is
# logged, and the job fails, for FailedJobsAlertJob to report, only once the
# same poll has failed for FOR in a row. Any other error fails it at once.
# When the failures began is kept in the cache; lost, the count starts again.
class PollingOutage
  FOR = 5.minutes

  def initialize(name)
    @key = "polling_outage/#{name}"
  end

  # Runs the block: true when it ran, false when a transient failure (one
  # `transient` matches with ===) was let pass.
  def ride_out(transient)
    yield
    Rails.cache.delete(@key)
    true
  rescue => problem
    raise unless transient.any? { it === problem }
    began = Rails.cache.fetch(@key) { Time.current.floor } # whole seconds, as travel and the logs keep them
    raise if began <= FOR.ago
    Rails.logger.warn("#{@key}: #{problem.class} since #{began.utc.iso8601}; trying again shortly")
    false
  end
end
