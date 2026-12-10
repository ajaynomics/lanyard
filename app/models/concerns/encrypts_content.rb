# Content, as distinct from credentials: read sealed or plain, written plain
# (ContentEncryptor). The release that seals content changes only this macro.
# Declare it after the attribute's normalizes, or an exact lookup misses
# what a sealing release wrote. Without a deterministic key, an install keeps
# a column read by exact value plain, as before, until it adds the key.
#
# Bodies are sealed already (Message, Note, TelegramMessage): they declare
# Rails' own `encrypts`, which writes sealed and, as every content column,
# still reads a row from before as plaintext (support_unencrypted_data).
# SealContentBodiesJob seals the rows written before, in batches.
module EncryptsContent
  extend ActiveSupport::Concern

  class_methods do
    def encrypts_content(*names, deterministic: false)
      if !deterministic
        encrypts(*names, encryptor: ContentEncryptor.new)
      elsif ActiveRecord::Encryption.config.has_deterministic_key?
        encrypts(*names, deterministic: { fixed: false }, encryptor: ContentEncryptor.new, previous: sealed_lookups)
      end
    end

    private
      # Rails' global previous schemes take on this attribute's encryptor, so
      # an exact lookup would try only plaintext. These seal the value looked
      # up as a sealing release did, under the current deterministic key and
      # each earlier one, for find_by, where and uniqueness.
      def sealed_lookups
        earlier = ActiveRecord::Encryption.config.previous_schemes.select(&:deterministic?).map(&:to_h)
        [ {}, *earlier ].map { it.merge(deterministic: true, encryptor: ActiveRecord::Encryption::Encryptor.new) }
      end
  end
end
