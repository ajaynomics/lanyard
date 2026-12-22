module DurableAssistants
  class Caldav
    class EventOnly
      class Collections
        def initialize(agent, urls:, entry:, full_access: false)
          @clients = urls.map { |collection| EventOnly.new(agent, collection:, entry:, full_access:) }.index_by(&:list)
        end

        def strict_reads! = @clients.each_value(&:strict_reads!)
        def within(seconds) = dup.tap { it.instance_variable_set(:@clients, @clients.transform_values { |client| client.within(seconds) }) }

        def lists = @clients.values.flat_map(&:lists)
        def items(list, ...) = pinned(list).items(list, ...)
        def item(list, ...) = pinned(list).item(list, ...)
        def put(list, ...) = pinned(list).put(list, ...)
        def delete(list, ...) = pinned(list).delete(list, ...)

        private
          def pinned(list)
            @clients.fetch(list) { raise Unlisted.new("That calendar is not in the owner's list.", status: 403) }
          end
      end
    end
  end
end
