# Writes content as plaintext, yet reads what a sealing release wrote:
# decrypting and recognising Rails' envelope are inherited. A release that
# writes no ciphertext can be rolled back to.
class ContentEncryptor < ActiveRecord::Encryption::Encryptor
  def encrypt(clear_text, **) = clear_text
end
