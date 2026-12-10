# A search (ContentSearch) over records listed by when each last changed,
# newest first, then by id. One that stops short says where to go on: a
# position in that order, "<microseconds>-<id>", after the last record it
# listed, or the last it read when it listed every match, so the next call
# neither skips a match nor lists one twice. A record changed since the
# search began moves ahead of it, out of the batches still to read.
module Tool::SearchesNewestFirst
  private
    # Up to limit matches, and what to say when there may be more.
    def search_newest_first(records, words, limit:, before:, &fields)
      search = ContentSearch.new(after(newest_first(records), before), words)
      matches = search.matching(&fields)
      last = matches.size > limit ? matches[limit - 1] : search.oldest
      [ matches.first(limit), ("There may be more. Call again with before: #{position(last)}." if last) ]
    end

    def newest_first(records) = records.order(updated_at: :desc, id: :desc)

    def after(records, before)
      return records unless before
      micros, id = before.split("-").map { Integer(it) }
      at = Time.at(0, micros, :usec)
      records.where(updated_at: ...at).or(records.where(updated_at: at, id: ...id))
    end

    def position(record) = "#{(record.updated_at.to_r * 1_000_000).to_i}-#{record.id}"
end
