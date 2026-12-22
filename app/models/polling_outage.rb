# A job or read that repeats on its own does not need to flood the error
# tracker on every failure: transient blips ride out FOR, a sustained outage
# reports once to Rails.error and stays quiet while it lasts, and recovery logs
# a single line and clears the state so a fresh outage reports again. Any
# non-transient error still raises at once.
class PollingOutage
  FOR = 5.minutes

  def initialize(name, context: {})
    @name = name
    @context = context
    @key = "polling_outage/#{name}"
    @reported_key = "#{@key}/reported_at"
  end

  # Runs the block: true when it ran, false when a transient failure (one
  # `transient` matches with ===) was ridden out or already reported.
  def ride_out(transient, severity: :error, context: {})
    yield
    recover
    true
  rescue => problem
    raise unless transient.any? { it === problem }
    began = Rails.cache.fetch(@key) { Time.current }
    if began <= FOR.ago
      report(problem, severity: severity, context: context.merge(outage: @name, since: began.utc.iso8601))
    else
      Rails.logger.warn("#{@key}: #{problem.class} since #{began.utc.iso8601}; trying again shortly")
    end
    false
  end

  def reported? = Rails.cache.read(@reported_key).present?

  # Reports an outage error once until `recover` clears it. Returns true when
  # reported, false when already reported for the current outage.
  def report(problem, severity: :error, context: {}, log: nil)
    return false if reported?
    Rails.cache.write(@reported_key, Time.current.floor)
    Rails.logger.error(log || "#{@key}: #{problem.class} (outage reported)")
    Rails.error.report(problem, handled: true, severity: severity, context: @context.merge(context))
    true
  end

  def recover
    began = Rails.cache.read(@key)
    reported_at = Rails.cache.read(@reported_key)
    return false unless began || reported_at
    Rails.cache.delete(@key) if began
    Rails.cache.delete(@reported_key) if reported_at
    Rails.logger.info("#{@key}: recovered (reported at #{reported_at.utc.iso8601})") if reported_at
    true
  end
end
