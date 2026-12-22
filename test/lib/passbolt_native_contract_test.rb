require "test_helper"

# Holds the JSON request contract between DurableAssistants::Passbolt::Native.call
# and passbolt-save/release-vault's ProductVaultRead: both sides check the same
# shared fixture literal so renaming or dropping any key fails on either side.
class PassboltNativeContractTest < ActiveSupport::TestCase
  FIXTURE = Rails.root.join("passbolt-save/release-vault/testdata/native_exchange_request.json")

  test "Native.call produces the exact shared JSON literal decoded by ProductVaultRead" do
    expected = FIXTURE.read.strip
    captured = nil
    original_exchange = DurableAssistants::Passbolt::Native.method(:exchange)
    DurableAssistants::Passbolt::Native.define_singleton_method(:exchange) do |input|
      captured = input.dup
      { "ok" => true }
    end

    begin
      result = DurableAssistants::Passbolt::Native.call(
        origin: "https://vault.example.test",
        key: "fixture-private-key",
        passphrase: "fixture-passphrase",
        operation: "screen-read",
        id: "22222222-2222-4222-8222-222222222222",
        internal_hosts: "vault.example.test:443",
        include_vault_user: true,
        expected_vault_user: "11111111-1111-4111-8111-111111111111"
      )
    ensure
      DurableAssistants::Passbolt::Native.define_singleton_method(:exchange, original_exchange)
      DurableAssistants::Passbolt::Native.private_class_method(:exchange)
    end

    assert_equal({ "ok" => true }, result)
    assert_equal expected, captured
  end

  test "Native.call reports error class via Rails.error without leaking markers or cause" do
    original_exchange = DurableAssistants::Passbolt::Native.method(:exchange)

    [ Fiddle::DLError.new("vault-canary-one"), JSON::ParserError.new("vault-canary-two") ].each do |boom|
      DurableAssistants::Passbolt::Native.define_singleton_method(:exchange) { |_| raise boom }
      error = nil
      report = assert_error_reported(DurableAssistants::Passbolt::Error) do
        error = assert_raises(DurableAssistants::Passbolt::Error) do
          DurableAssistants::Passbolt::Native.call(
            origin: "https://vault.example.test",
            key: "fixture-private-key",
            passphrase: "fixture-passphrase",
            operation: "list"
          )
        end
      end

      assert report.handled
      assert_includes report.error.message, boom.class.name
      assert_nil report.error.cause
      assert_equal "The password manager could not be reached.", error.message
      assert_nil error.cause
      [ "vault-canary-one", "vault-canary-two", "fixture-private-key", "fixture-passphrase" ].each do |marker|
        assert_not_includes report.inspect, marker
        assert_not_includes error.inspect, marker
      end
    end
  ensure
    DurableAssistants::Passbolt::Native.define_singleton_method(:exchange, original_exchange)
    DurableAssistants::Passbolt::Native.private_class_method(:exchange)
  end

  test "Native.call reports closed safe context and replaces unknown operations" do
    original_exchange = DurableAssistants::Passbolt::Native.method(:exchange)
    DurableAssistants::Passbolt::Native.define_singleton_method(:exchange) { |_| raise Fiddle::DLError.new("vault-canary-one") }

    list_report = assert_error_reported(DurableAssistants::Passbolt::Error) do
      assert_raises(DurableAssistants::Passbolt::Error) do
        DurableAssistants::Passbolt::Native.call(
          origin: "https://vault.example.test",
          key: "fixture-private-key",
          passphrase: "fixture-passphrase",
          operation: "list"
        )
      end
    end
    assert_equal({ operation: "list", error_class: "Fiddle::DLError" }, list_report.context.except(:rails, :job))
    assert_includes list_report.error.message, "list"
    assert_includes list_report.error.message, "Fiddle::DLError"
    assert_not_includes list_report.inspect, "vault-canary-one"

    unknown_report = assert_error_reported(DurableAssistants::Passbolt::Error) do
      assert_raises(DurableAssistants::Passbolt::Error) do
        DurableAssistants::Passbolt::Native.call(
          origin: "https://vault.example.test",
          key: "fixture-private-key",
          passphrase: "fixture-passphrase",
          operation: "secret-op-canary"
        )
      end
    end
    assert_equal({ operation: "unknown", error_class: "Fiddle::DLError" }, unknown_report.context.except(:rails, :job))
    assert_not_includes unknown_report.inspect, "secret-op-canary"
  ensure
    DurableAssistants::Passbolt::Native.define_singleton_method(:exchange, original_exchange)
    DurableAssistants::Passbolt::Native.private_class_method(:exchange)
  end

  test "Native.call reports operation and return length when ProductVaultRead returns -1 or overflows" do
    original_dlopen = Fiddle.method(:dlopen)
    original_function_new = Fiddle::Function.method(:new)
    fake_handle = { "ProductVaultRead" => Object.new }
    Fiddle.define_singleton_method(:dlopen) { |_path| fake_handle }

    [
      [ "read", -1 ],
      [ "list", DurableAssistants::Passbolt::Native::CAPACITY + 1 ]
    ].each do |operation, return_length|
      fake_function = Struct.new(:code) do
        def call(_input, _size, _output, _capacity) = code
      end.new(return_length)
      Fiddle::Function.define_singleton_method(:new) { |*| fake_function }

      error = nil
      report = assert_error_reported(DurableAssistants::Passbolt::Error) do
        error = assert_raises(DurableAssistants::Passbolt::Error) do
          DurableAssistants::Passbolt::Native.call(
            origin: "https://vault.example.test",
            key: "fixture-private-key",
            passphrase: "fixture-passphrase",
            operation:,
            id: "22222222-2222-4222-8222-222222222222"
          )
        end
      end

      assert report.handled
      assert_nil report.error.cause
      assert_equal(
        { operation:, error_class: "DurableAssistants::Passbolt::Native::BadReply", return_length: },
        report.context.except(:rails, :job)
      )
      assert_includes report.error.message, operation
      assert_includes report.error.message, "returned #{return_length}"
      assert_not_includes report.error.message, "DurableAssistants::Passbolt::Error"
      assert_equal "The password manager could not be reached.", error.message
      assert_nil error.cause
      [ "22222222-2222-4222-8222-222222222222", "vault.example.test", "fixture-private-key", "fixture-passphrase" ].each do |marker|
        assert_not_includes report.inspect, marker
        assert_not_includes error.inspect, marker
      end
    end
  ensure
    Fiddle.define_singleton_method(:dlopen, original_dlopen)
    Fiddle::Function.define_singleton_method(:new, original_function_new)
  end

  test "Native.call suppresses reporting when report: false" do
    original_exchange = DurableAssistants::Passbolt::Native.method(:exchange)
    DurableAssistants::Passbolt::Native.define_singleton_method(:exchange) { |_| raise Fiddle::DLError.new("vault-canary-one") }

    error = nil
    assert_no_error_reported do
      error = assert_raises(DurableAssistants::Passbolt::Error) do
        DurableAssistants::Passbolt::Native.call(
          origin: "https://vault.example.test",
          key: "fixture-private-key",
          passphrase: "fixture-passphrase",
          operation: "read",
          id: "22222222-2222-4222-8222-222222222222",
          report: false
        )
      end
    end
    assert_equal "The password manager could not be reached.", error.message
    assert_nil error.cause
  ensure
    DurableAssistants::Passbolt::Native.define_singleton_method(:exchange, original_exchange)
    DurableAssistants::Passbolt::Native.private_class_method(:exchange)
  end
end
