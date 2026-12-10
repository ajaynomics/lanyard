# The records, in a scope's own order, whose words contain a query. Matched
# in Ruby, as Rails reads each record, not with SQL LIKE: the search keeps
# working once content is stored encrypted, and its case is any language's.
# Each call reads one batch, so it stays bounded; #oldest is the last record
# read while older ones remain, where the caller's next batch starts.
class ContentSearch
  BATCH = 500

  def initialize(scope, words)
    @scope, @words = scope, words.to_s.strip.downcase
  end

  def matching(&words)
    batch.select { |record| Array(words.call(record)).any? { it.to_s.downcase.include?(@words) } }
  end

  def oldest = (batch.last if read.size > BATCH)

  private
    def batch = read.first(BATCH)
    def read = @read ||= @scope.limit(BATCH + 1).to_a
end
