# The prompt cache in words (Message::PromptCache): in Details, for a reply that
# missed it and for the cache's minutes, and on the settings pages whose changes start it
# over. "Read again in full" is what a miss costs, whoever pays: an API key at
# the full price, a subscription out of its usage limit.
module PromptCacheHelper
  CACHE_MISS_REASONS = {
    "summary" => "after earlier messages were summarized",
    "model" => "after the model changed",
    "changed" => "after the agent’s instructions, notes, skills or tools changed"
  }.freeze

  # "Cache missed: 84k tokens read again in full, after 2 hours idle (the cache keeps an hour)."
  # After a summary the prompt shrank, so it says by how much:
  # "Cache missed: earlier messages were summarized (252k → 61k); 38k new tokens read in full."
  def cache_miss_line(message)
    return unless (miss = message.cache_miss)
    if miss["reason"] == "summary" && miss["before"]
      return "Cache missed: earlier messages were summarized (#{thousands(miss["before"].to_i)} → #{thousands(message.prompt_tokens)}); " \
        "#{thousands(miss["tokens"].to_i)} new tokens read in full."
    end
    why = if miss["reason"] == "idle"
      "after #{distance_of_time_in_words(miss["idle"].to_i)} idle (the cache keeps #{cache_window((miss["ttl"] || Message::PromptCache::SHORT).to_i)})"
    else
      CACHE_MISS_REASONS[miss["reason"]]
    end
    "Cache missed: #{thousands(miss["tokens"].to_i)} tokens read again in full, #{why}."
  end

  # What Details says of the cache, kept current by cache_timer_controller,
  # which says the same three things.
  def cache_timer_text(expires_at, tokens, warning)
    left = expires_at - Time.current
    soon = left <= 60 ? "under a minute" : pluralize((left / 60).ceil, "minute")
    if left <= 0 then "Cache lapsed: your next message reads all #{tokens} tokens again."
    elsif left <= warning then "Cache lapses in #{soon}. After that, your next message reads all #{tokens} tokens again."
    else "Cache warm for #{pluralize((left / 60).ceil, "more minute")}."
    end
  end

  def cache_level(expires_at, warning)
    left = expires_at - Time.current
    left <= 0 ? "over" : left <= warning ? "near" : "warm"
  end

  # "an hour", "5 minutes"
  def cache_window(seconds) = seconds >= 1.hour ? "an hour" : pluralize(seconds / 60, "minute")

  def percent(rate) = number_to_percentage(rate * 100, precision: 0)
end
