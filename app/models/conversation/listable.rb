# The agent list's search, sort and filter: one row per agent, its thread. Each scope answers one
# question and treats input it does not know as its default, so a hand-edited
# address shows a list rather than an error.
module Conversation::Listable
  extend ActiveSupport::Concern

  PER_PAGE = 30

  # The newest words with_preview read, as Message reads them: a SQL alias
  # does not take the encryption of the column it came from.
  def preview = (Message.type_for_attribute("content").deserialize(self[:preview]) if has_attribute?(:preview))

  included do
    # The agents' own threads, not their branches.
    scope :threads, -> { where(parent_id: nil) }

    scope :filtered_by, ->(key) {
      case key.to_s
      when "waiting" then active.where(status: "waiting")
      when "archived" then archived
      when "all" then all
      else active
      end
    }
  end

  class_methods do
    # A message's words are searched one agent at a time, in Ruby (Agent::MessageSearch).
    def search(query)
      return all unless query.present?

      pattern = "%#{sanitize_sql_like(query.to_s.strip)}%"
      if postgresql_listing?
        # Match SQLite's ASCII-only case folding, independent of locale.
        where(<<~SQL.squish, pattern)
          EXISTS (SELECT 1 FROM agents WHERE agents.id = conversations.agent_id
            AND translate(agents.name, 'ABCDEFGHIJKLMNOPQRSTUVWXYZ', 'abcdefghijklmnopqrstuvwxyz') COLLATE "C"
              LIKE translate(?, 'ABCDEFGHIJKLMNOPQRSTUVWXYZ', 'abcdefghijklmnopqrstuvwxyz') COLLATE "C" ESCAPE chr(92))
        SQL
      else
        where("EXISTS (SELECT 1 FROM agents WHERE agents.id = conversations.agent_id AND agents.name LIKE ? ESCAPE '\\')", pattern)
      end
    end

    # Keep prose between calls. Use the saved mark (Message.content_metadata)
    # or read older rows from their words, without loading each thread.
    def with_preview
      select(arel_table[Arel.star], <<~SQL.squish)
        (SELECT messages.content FROM messages WHERE messages.conversation_id = conversations.id
          AND (messages.request_id IS NULL OR messages.request_id NOT LIKE '#{Message::AGENTS_ONLY}%')
          AND (messages.list_preview = TRUE OR (messages.list_preview IS NULL
            AND messages.role IN ('user', 'assistant') AND #{legacy_preview.squish}))
          ORDER BY messages.entry_id DESC, messages.id DESC LIMIT 1) AS preview
      SQL
    end

    def sorted_by(key)
      case key.to_s
      when "title"
        ordering = if postgresql_listing?
          Arel.sql(%q{translate(agents.name, 'ABCDEFGHIJKLMNOPQRSTUVWXYZ', 'abcdefghijklmnopqrstuvwxyz') COLLATE "C", conversations.id DESC})
        else
          Arel.sql("agents.name COLLATE NOCASE, conversations.id DESC")
        end
        joins(:agent).order(ordering)
      when "created" then order(created_at: :desc, id: :desc)
      else by_news
      end
    end

    private
      def postgresql_listing? = connection_pool.db_config.adapter == "postgresql"

      def legacy_preview
        if postgresql_listing?
          whitespace = "chr(9) || chr(10) || chr(13) || ' '"
          <<~SQL
            btrim(messages.content, #{whitespace}) <> ''
            AND NOT (messages.role = 'assistant' AND json_array_length(messages.tool_calls) > 0
              AND translate(messages.content, #{whitespace}, '')
                IS NOT DISTINCT FROM (SELECT string_agg('[tool:' || (value->>'name') || ']', '' ORDER BY ordinality)
                    FROM json_array_elements(messages.tool_calls) WITH ORDINALITY))
          SQL
        else
          <<~SQL
            trim(messages.content, char(9, 10, 13, 32)) <> ''
            AND NOT (messages.role = 'assistant' AND json_array_length(messages.tool_calls) > 0
              AND replace(replace(replace(replace(messages.content, ' ', ''), char(9), ''), char(10), ''), char(13), '')
                IS (SELECT group_concat('[tool:' || json_extract(value, '$.name') || ']', '' ORDER BY key)
                    FROM json_each(messages.tool_calls)))
          SQL
        end
      end
  end
end
