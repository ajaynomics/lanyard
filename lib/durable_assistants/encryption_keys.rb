# Active Record encryption keys derived from a secret_key_base, the same in
# every process (config/initializers/active_record_encryption.rb).
#
# They were derived through Rails.application.key_generator, which takes
# ActiveSupport::KeyGenerator's digest when it is first built and keeps it for
# the process. Rails sets that digest to SHA256 only after initialization. A
# process that eager-loads (the web, jobs, bin/rails runner and console in
# production) runs the initializer while loading its models, before that, and
# derived its keys with SHA1; a Rake task (`bin/rails <task>`) does not
# eager-load, runs it later, and derived them with SHA256: one secret, two
# sets of keys, and what a task wrote the web could not read.
#
# So the digest is named here. SHA1 encrypts: it is what every web and job
# process has always used, so what an install holds stays as it is. SHA256
# only decrypts, for what a task wrote before.
class DurableAssistants::EncryptionKeys
  ENCRYPTING = OpenSSL::Digest::SHA1
  DECRYPTING_TOO = OpenSSL::Digest::SHA256

  def initialize(secret_key_base)
    @secret_key_base = secret_key_base
  end

  def config(digest = ENCRYPTING)
    { primary_key: derive_password("primary_key", digest),
      key_derivation_salt: derive_password("salt", digest),
      deterministic_key: derive_password("deterministic_key", ENCRYPTING) }
  end

  # Every key decrypts; Active Record encrypts with the last.
  def provider = ActiveRecord::Encryption::KeyProvider.new(keys)

  def keys
    [ DECRYPTING_TOO, ENCRYPTING ].map do |digest|
      config(digest).values_at(:primary_key, :key_derivation_salt).then { self.class.derive(*it) }
    end
  end

  def deterministic_provider
    ActiveRecord::Encryption::KeyProvider.new(self.class.derive(*config.values_at(:deterministic_key, :key_derivation_salt)))
  end

  def inspect = "#<#{self.class.name}>"

  # The second derivation uses Rails' digest, but the source install's salt.
  def self.derive(password, salt)
    generator = ActiveSupport::KeyGenerator.new(password, hash_digest_class: ActiveRecord::Encryption.config.hash_digest_class)
    ActiveRecord::Encryption::Key.new(generator.generate_key(salt, ActiveRecord::Encryption.cipher.key_length))
  end

  private
    def derive_password(label, digest)
      generator = ActiveSupport::KeyGenerator.new(@secret_key_base, iterations: 1000, hash_digest_class: digest)
      generator.generate_key("active_record_encryption/#{label}", 32).unpack1("H*")
    end
end
