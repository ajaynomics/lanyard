# The other install's Active Record encryption keys, to read its encrypted
# columns before each is written again under this install's own. Given as its
# secret_key_base, from which it derives them as DurableAssistants::EncryptionKeys
# does, as the explicit keys it was given (active_record_encryption.primary_key
# and key_derivation_salt, with deterministic_key if it set one), or both: an
# install that moved from derived keys to explicit ones still holds what the
# derived keys sealed.
# Held only in memory, and never shown.
class Workspace::Import::Keys
  # A YAML file: what `bin/rails credentials:show` prints for that install,
  # or just its `secret_key_base:`, with any explicit keys it had beside it.
  def self.load(path)
    settings = YAML.safe_load_file(path).to_h
    encryption = settings["active_record_encryption"].to_h.symbolize_keys
    new(secret_key_base: settings["secret_key_base"], **encryption.slice(:primary_key, :deterministic_key, :key_derivation_salt))
  end

  def initialize(secret_key_base: nil, primary_key: nil, deterministic_key: nil, key_derivation_salt: nil)
    keys = []
    if secret_key_base.present?
      derived = DurableAssistants::EncryptionKeys.new(secret_key_base)
      keys.concat(derived.keys)
      keys << derived.deterministic_provider.encryption_key
    end
    if primary_key.present? && key_derivation_salt.present?
      keys.concat(Array(primary_key).map { DurableAssistants::EncryptionKeys.derive(it, key_derivation_salt) })
      keys << DurableAssistants::EncryptionKeys.derive(deterministic_key, key_derivation_salt) if deterministic_key.present?
    end
    raise Workspace::Import::Refused, "The other install's secret_key_base, or its primary key and key derivation salt, are needed" if keys.empty?
    @provider = ActiveRecord::Encryption::KeyProvider.new(keys)
  end

  # Plaintext passes only where the column allows it, and only if it is not
  # Rails' envelope: a missing or wrong key must not pass ciphertext as words.
  def decrypt(value, allow_plain: false)
    encryptor = ActiveRecord::Encryption::Encryptor.new
    return value if allow_plain && !encryptor.encrypted?(value)
    encryptor.decrypt(value, key_provider: @provider)
  end

  def inspect = "#<#{self.class.name}>"
end
