require "fiddle"
require "json"

module DurableAssistants
  module Passbolt
    class Native
      CAPACITY = 8 * 1024 * 1024
      LIBRARY = "/usr/local/lib/lanyard-release-vault.so".freeze
      OPERATIONS = %w[ list metadata read screen-read ].freeze

      # Carried out of exchange so Native.call can report the FFI return length
      # without leaking any request or reply bytes.
      class BadReply < StandardError
        attr_reader :length

        def initialize(length)
          @length = length
          super("ProductVaultRead returned #{length}")
        end
      end

      def self.call(origin:, key:, passphrase:, operation:, id: nil, internal_hosts: "", include_vault_user: nil, expected_vault_user: nil, report: true)
        input = JSON.generate({ origin:, key:, passphrase:, operation:, id:, internal_hosts:, include_vault_user:, expected_vault_user: }.compact)
        return exchange(input) unless Fiber.scheduler

        Thread.new do
          Thread.current.report_on_exception = false
          exchange(input)
        end.value
      rescue StandardError => error
        context = report_context(operation, error)
        Passbolt.report_safely(Error, report_message(context), context:) if report
        raise Error.new("The password manager could not be reached.", report_context: context), cause: nil
      end

      def self.report_context(operation, error)
        safe_operation = OPERATIONS.include?(operation.to_s) ? operation.to_s : "unknown"
        context = { operation: safe_operation, error_class: error.class.name }
        context[:return_length] = error.length if error.is_a?(BadReply)
        context
      end
      private_class_method :report_context

      def self.report_message(context)
        detail = context.key?(:return_length) ? "returned #{context[:return_length]}" : context[:error_class]
        "Native password manager failed (#{context[:operation]}, #{detail})"
      end
      private_class_method :report_message

      def self.exchange(input)
        output = "\0".b * CAPACITY
        # Load in the serving worker, never before Falcon forks. The process
        # holds the keys and result; no helper, command line or temp key file.
        handle = Fiddle.dlopen(LIBRARY)
        pointer, integer = Fiddle::TYPE_VOIDP, Fiddle::TYPE_INT
        function = Fiddle::Function.new(handle["ProductVaultRead"], [ pointer, integer, pointer, integer ], integer)
        length = function.call(input, input.bytesize, output, CAPACITY)
        raise BadReply.new(length) unless length.positive? && length <= CAPACITY
        JSON.parse(output.byteslice(0, length))
      ensure
        output&.replace("\0".b * CAPACITY)
        input.replace("\0" * input.bytesize)
      end
      private_class_method :exchange
    end
  end
end
