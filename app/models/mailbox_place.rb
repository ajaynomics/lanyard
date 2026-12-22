# Where a box the install reads has been read to: its UIDVALIDITY and the last
# UID taken, one row a box, by name. Only the install's catch-all keeps one
# (CatchAllFetchJob). Kept in the database with the mail it brought in, never
# only in the cache: Lanyard moved to PostgreSQL with an empty cache, its
# catch-all was read again from its first message, and mail Action Mailbox had
# let go of 30 days on reached agents that had it a month before (GlitchTip 2544).
class MailboxPlace < ApplicationRecord
  CATCH_ALL = "catch_all".freeze

  validates :name, presence: true

  # [validity, last UID], or nil for a box never read.
  def self.of(name) = where(name: name).pick(:validity, :last_uid)

  def self.move!(name, validity, last_uid) = upsert({ name: name, validity: validity, last_uid: last_uid }, unique_by: :name)
end
