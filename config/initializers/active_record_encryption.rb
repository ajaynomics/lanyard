# Encrypted columns need keys. Without explicit ones, derive all three from
# secret_key_base so there is no second secret to keep and back up; rotating
# it then makes stored credentials unreadable, and a person enters them again.
# Derived the same in a web, job or task process (DurableAssistants::EncryptionKeys).
#
# Explicit keys (ENV first, then credentials, as Rails reads them before this
# hook) encrypt from then on, but the derived keys still decrypt: what an
# install wrote before it moved to explicit keys stays readable. The primary
# key and salt go together. The deterministic key is optional, as in Rails:
# without it a column read by exact value fails where it is used, with Rails'
# "Missing Active Record encryption credential" error.
ActiveSupport.on_load(:active_record_encryption) do
  explicit = {
    primary_key: Rails.app.creds.option(:active_record_encryption, :primary_key),
    deterministic_key: Rails.app.creds.option(:active_record_encryption, :deterministic_key),
    key_derivation_salt: Rails.app.creds.option(:active_record_encryption, :key_derivation_salt)
  }.compact_blank
  keys = DurableAssistants::EncryptionKeys.new(Rails.application.secret_key_base)

  if explicit.empty?
    ActiveRecord::Encryption.configure(**keys.config, **Rails.application.config.active_record.encryption)
    ActiveRecord::Encryption.default_context.key_provider = keys.provider
  elsif explicit.key?(:primary_key) && explicit.key?(:key_derivation_salt)
    current_keys = Array(explicit.fetch(:primary_key)).map do |password|
      DurableAssistants::EncryptionKeys.derive(password, explicit.fetch(:key_derivation_salt))
    end
    ActiveRecord::Encryption.default_context.key_provider = ActiveRecord::Encryption::KeyProvider.new(keys.keys + current_keys)
    ActiveRecord::Encryption.config.previous = [ { deterministic: true, key_provider: keys.deterministic_provider } ]
  else
    raise ActiveRecord::Encryption::Errors::Configuration,
      "Set the Active Record encryption primary key and key derivation salt together (the deterministic key is optional), or none of them"
  end
end
