module DurableAssistants::Google
  # Adds and removes labels on threads: a label of the person's own, from
  # list_labels, or Gmail's INBOX, UNREAD, STARRED and IMPORTANT. That is how
  # mail is moved (its new label added, INBOX removed), archived, or marked read
  # or unread, and each is undone the same way, so nobody is asked first. Trash,
  # spam, sent and drafts are not labels here: trash_threads asks the person
  # first, and nothing marks spam or changes what was sent or drafted.
  class Gmail::Labels < Gmail::ThreadChange
    NAME = "label_threads"
    DONE = :labelled
    VERB = "Label change"
    MAX_LABELS = 20
    KEPT_OUT = %w[ TRASH SPAM SENT DRAFT ].freeze
    LABELS_SCHEMA = {
      "type" => "array", "maxItems" => MAX_LABELS,
      "items" => { "type" => "string", "minLength" => 1, "maxLength" => ID_LENGTH, "pattern" => "^[A-Za-z0-9_-]+$" }
    }.freeze

    def initialize(ids, add: nil, remove: nil)
      super(ids)
      @add, @remove = [ add, remove ].map { labels(it) }
      raise Error, "Give a label to add or to remove." if @add.empty? && @remove.empty?
      if (@add + @remove).intersect?(KEPT_OUT)
        raise Error, "Trash is trash_threads, which asks the person first; spam, sent and drafts aren't changed here."
      end
      raise Error, "A label can't be added and removed at once: #{(@add & @remove).join(', ')}." if @add.intersect?(@remove)
    end

    private
      def change(token, id) = modify(token, id, addLabelIds: @add, removeLabelIds: @remove)

      def labels(given)
        given = Array(given)
        unless given.length <= MAX_LABELS && given.all? { it.is_a?(String) && it.bytesize.between?(1, ID_LENGTH) && it.ascii_only? && it.match?(/\A[A-Za-z0-9_-]+\z/) }
          raise Error, "Give up to #{MAX_LABELS} label IDs from list_labels."
        end
        given.uniq
      end
  end
end
