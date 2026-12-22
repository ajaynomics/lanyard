# A server that is down or rate-limited is left alone for a while, so an agent
# doesn't call it again and again: once, an agent called a rate-limited one
# 1,410 times in an hour. Five such failures in a row (unreachable, or an
# answer that says it is limited or unavailable) rest it for two minutes; the
# first failure after that rests it again, and an answer that works starts the
# count over. A tool's own error ("not found") and a sign-in are not failures
# of the server. Kept in Rails.cache, per server.
class McpServer::Backoff
  LIMIT = 5
  WINDOW = 5.minutes
  COOLDOWN = 2.minutes
  # What a server says when it is limited or unavailable, not about the call.
  UNAVAILABLE = Regexp.union(/rate[ _-]?limit/i, /too many requests/i, /internal error handling initialize/i, /(?:service|temporarily) unavailable/i,
    /\b(?:http|status|code|error)\W{0,3}(?:429|50[234])\b/i)

  def self.unavailable?(text) = UNAVAILABLE.match?(text.to_s)

  def initialize(server)
    @server = server
  end

  def open? = Rails.cache.read(key(:open)).present?

  def failed
    failures = Rails.cache.increment(key(:failures), 1, expires_in: WINDOW).to_i
    return if failures < LIMIT
    # increment keeps the count's first expiry (Solid Cache, MemoryStore): one still failing keeps its count.
    Rails.cache.write(key(:failures), failures, expires_in: WINDOW)
    Rails.cache.write(key(:open), true, expires_in: COOLDOWN)
  end

  def succeeded = Rails.cache.delete(key(:failures))

  def refusal = "#{@server} is temporarily unavailable or rate-limited. Wait a couple minutes before trying it again, and move on to other work or tell the person."

  private
    def key(part) = "mcp_server:#{@server.id}:backoff:#{part}"
end
