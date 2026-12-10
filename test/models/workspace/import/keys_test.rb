require "test_helper"

# The other install's keys, made up. One that moved from keys derived from its
# secret_key_base to explicit ones holds values sealed under each.
class Workspace::Import::KeysTest < ActiveSupport::TestCase
  SECRET = "made-up-secret-key-base-of-the-other-install-0123456789abcdef".freeze
  EXPLICIT = { primary_key: "made-up-primary-key", deterministic_key: "made-up-deterministic-key", key_derivation_salt: "made-up-salt" }.freeze

  test "a file with both its secret_key_base and its explicit keys reads what each sealed, deterministic values too" do
    derived = DurableAssistants::EncryptionKeys.new(SECRET)
    sealed = {
      "derived" => seal("derived", derived.provider),
      "derived deterministic" => seal("derived deterministic", derived.deterministic_provider, deterministic: true),
      "explicit" => seal("explicit", ActiveRecord::Encryption::KeyProvider.new(key(:primary_key))),
      "explicit deterministic" => seal("explicit deterministic", ActiveRecord::Encryption::KeyProvider.new(key(:deterministic_key)), deterministic: true)
    }

    keys = Tempfile.create("keys") do |file|
      file.write({ "secret_key_base" => SECRET, "active_record_encryption" => EXPLICIT.stringify_keys }.to_yaml)
      file.flush
      Workspace::Import::Keys.load(file.path)
    end

    sealed.each { |plaintext, ciphertext| assert_equal plaintext, keys.decrypt(ciphertext) }
  end

  test "explicit keys alone still read what they sealed, and too few are refused" do
    keys = Workspace::Import::Keys.new(**EXPLICIT.except(:deterministic_key))

    assert_equal "explicit", keys.decrypt(seal("explicit", ActiveRecord::Encryption::KeyProvider.new(key(:primary_key))))
    assert_raises(Workspace::Import::Refused) { Workspace::Import::Keys.new(primary_key: EXPLICIT[:primary_key]) }
  end

  test "plaintext passes only where the column allows it, and never an envelope the keys cannot open" do
    keys = Workspace::Import::Keys.new(**EXPLICIT)
    other = seal("someone else's", ActiveRecord::Encryption::KeyProvider.new(DurableAssistants::EncryptionKeys.derive("other-key", "other-salt")))

    assert_equal "omar@example.com", keys.decrypt("omar@example.com", allow_plain: true)
    assert_raises(ActiveRecord::Encryption::Errors::Decryption, ActiveRecord::Encryption::Errors::Encoding) { keys.decrypt("omar@example.com") }
    assert_raises(ActiveRecord::Encryption::Errors::Decryption, ActiveRecord::Encryption::Errors::Encoding) { keys.decrypt(other, allow_plain: true) }
  end

  private
    def key(name) = DurableAssistants::EncryptionKeys.derive(EXPLICIT.fetch(name), EXPLICIT.fetch(:key_derivation_salt))

    def seal(text, provider, deterministic: false)
      ActiveRecord::Encryption::Encryptor.new.encrypt(text, key_provider: provider, cipher_options: { deterministic: })
    end
end
