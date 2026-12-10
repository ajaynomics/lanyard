class TenantUsername
  class Dictionary
    class Invalid < StandardError; end

    MAX_BYTES = 256.kilobytes
    KEYS = %w[ folded_reservations ldnoobw reserved_names substring_exceptions ].freeze
    ENTRY = /\A[a-z0-9]+(?:[ -][a-z0-9]+)*\z/
    EXCEPTION = /\A[a-z]+\z/
    LEET = { "o" => "[o0]", "l" => "[l1]", "i" => "[i1]", "e" => "[e3]", "s" => "[s5]" }.freeze

    def self.from_private_file(path, sha256:)
      File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
        stat = file.stat
        raise Invalid unless stat.file? && stat.uid == Process.euid && (stat.mode & 0o077).zero?

        bytes = file.read(MAX_BYTES + 1)
        raise Invalid unless bytes && bytes.bytesize <= MAX_BYTES && Digest::SHA256.hexdigest(bytes) == sha256

        lists = JSON.parse(bytes)
        raise Invalid unless lists.is_a?(Hash) && lists.keys.sort == KEYS

        new(**lists.transform_keys(&:to_sym))
      end
    rescue Invalid, SystemCallError, TypeError, ArgumentError, JSON::ParserError
      raise Invalid, "Private username dictionary is missing or invalid", cause: nil
    end

    def initialize(reserved_names:, folded_reservations:, ldnoobw:, substring_exceptions:)
      unless [ reserved_names, folded_reservations ].all? { |list| valid_words?(list, FORMAT) } && valid_words?(ldnoobw, ENTRY)
        raise ArgumentError, "Reviewed username lists must contain normalized ASCII entries"
      end
      unless valid_words?(substring_exceptions, EXCEPTION) && substring_exceptions.uniq.size == 3 && (substring_exceptions - ldnoobw).empty?
        raise ArgumentError, "Use the three distinct reviewed LDNOOBW substring exceptions"
      end

      @reserved_names = (reserved_names | folded_reservations).map { it.delete("0-9-") }.to_set
      @folded_reservations = Regexp.union(folded_reservations.map { /\A#{spelling(it.delete("-"))}\z/ })
      words = ldnoobw.map { it.tr(" ", "-") }.uniq
      @whole_words = Regexp.union(words.map { /(?:\A|-)#{spelling(it)}(?:\z|-)/ })
      @compact_words = Regexp.union(words.map { /\A#{spelling(it.delete("-"))}\z/ })
      @substrings = Regexp.union(substring_exceptions.map { /#{spelling(it)}/ })
    end

    def held?(name)
      compact = name.delete("-")
      letters_only = name.delete("0-9-")
      @reserved_names.include?(letters_only) || @folded_reservations.match?(compact) ||
        @whole_words.match?(name) || @whole_words.match?(name.delete("0-9")) ||
        @compact_words.match?(compact) || @compact_words.match?(letters_only) ||
        @substrings.match?(compact) || @substrings.match?(letters_only)
    end

    private
      def valid_words?(list, format)
        list.is_a?(Array) && list.any? && list.all? { it.is_a?(String) && it.ascii_only? && format.match?(it) }
      end

      def spelling(word)
        word.chars.map { LEET.fetch(it, it) }.join
      end
  end
end
