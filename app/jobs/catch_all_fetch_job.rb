# The install's catch-all box (docs/email.md), deliberately global: new mail
# in it goes to Action Mailbox, which routes it to the agents it names
# (AgentsMailbox), whoever owns them. Texts arrive here too, forwarded as
# mail (docs/phone.md).
#
# Queued each minute by EmailFetchJob, and the moment the server says a
# message landed (MailIdler). One read of the box at a time: a read still
# running when the next is queued drops the next, so two never take the same
# message. Where it got to is kept in the database (MailboxPlace), never only
# in the cache: Lanyard moved to PostgreSQL with an empty cache, the box was
# read again from its start, and mail Action Mailbox had let go of 30 days on
# reached its agents again (GlitchTip 2544). One a release before kept in the
# cache (LEGACY_LAST_UID_KEY) is taken over at the next read.
class CatchAllFetchJob < ApplicationJob
  class Stalled < StandardError; end
  class EmptyMessage < StandardError; end

  queue_as :mail
  limits_concurrency key: "email", duration: 15.minutes, on_conflict: :discard

  # SQLite's single-writer lock on primary busy past its 5 s wait: the box's
  # place is not advanced, so next minute's read picks up the message; a PostgreSQL
  # StatementTimeout (not caused by SQLite3::BusyException) still raises at once.
  SQLITE_BUSY = ->(error) { error.is_a?(ActiveRecord::StatementTimeout) && defined?(SQLite3::BusyException) && error.cause.is_a?(SQLite3::BusyException) }
  TRANSIENT = [ *DurableAssistants::Email::TRANSIENT, SQLITE_BUSY ].freeze
  STALL_AFTER = 15.minutes
  LEGACY_LAST_UID_KEY = "email/last_uid"
  LAST_PICKUP_KEY = "email/catch_all_last_pickup_at"

  class << self
    def stall_outage = PollingOutage.new("catch_all_stall")

    # [validity, last UID] the box was read to, or nil before its first read.
    def place = MailboxPlace.of(MailboxPlace::CATCH_ALL) || Rails.cache.read(LEGACY_LAST_UID_KEY)

    def record_pickup
      Rails.cache.write(LAST_PICKUP_KEY, Time.current.floor)
      stall_outage.recover
    end

    # Called each minute by EmailFetchJob (outside this job's concurrency key,
    # so on_conflict: :discard cannot hide a stuck slot) and when PollingOutage
    # rides out a transient failure. Reports one error per stall once STALL_AFTER
    # has passed without a completed pickup while unread mail waits (or the box
    # cannot be reached).
    def check_stall(reason: nil)
      return unless DurableAssistants::Email.inbox?
      last_uid = place
      last = Rails.cache.fetch(LAST_PICKUP_KEY) { seed_last_pickup(last_uid) }
      return if last > STALL_AFTER.ago
      return if stall_outage.reported?

      validity, after = last_uid || [ nil, 0 ]
      reason ||= unread_or_unreachable(after: after, validity: validity)
      return unless reason

      stall_outage.report(
        Stalled.new("Catch-all mail pickup stalled for #{STALL_AFTER.in_minutes.to_i} minutes"),
        severity: :error,
        context: { last_pickup_at: last.utc.iso8601, after_uid: after, reason: reason },
        log: "Catch-all mail pickup stalled since #{last.utc.iso8601} (#{reason}, after_uid=#{after})"
      )
    end

    private
      # On a LAST_PICKUP_KEY miss (eviction or first deploy of check_stall),
      # seed from the last stored inbound email only while the box's place is
      # known: before its first read, after is 0 and waiting? would match
      # historical mail before CatchAllFetchJob runs once.
      def seed_last_pickup(last_uid)
        (last_uid && ActionMailbox::InboundEmail.maximum(:created_at)&.floor) || Time.current.floor
      end

      def unread_or_unreachable(after:, validity:)
        "unread_mail" if DurableAssistants::Email.waiting?(after: after, validity: validity)
      rescue *DurableAssistants::Email::TRANSIENT => problem
        problem.class.name
      end
  end

  def perform
    return unless DurableAssistants::Email.inbox?
    busy = false
    ran = PollingOutage.new("catch_all_fetch").ride_out(TRANSIENT) do
      read
    rescue => problem
      busy = true if SQLITE_BUSY === problem
      raise
    end
    if ran
      self.class.record_pickup
    else
      self.class.check_stall(reason: busy ? "busy" : "out_of_reach")
    end
  end

  private
    def read
      validity, after = self.class.place || [ nil, 0 ]
      DurableAssistants::Email.fetch(after: after, validity: validity) do |current, uid, raw|
        if raw.blank?
          Rails.logger.warn("Catch-all mail pickup: skipped message UID #{uid} with no body (#{EmptyMessage.name})")
          Rails.error.report(
            EmptyMessage.new("Catch-all skipped message with no body"),
            handled: true,
            context: { uid: uid }
          )
        else
          ActionMailbox::InboundEmail.create_and_extract_message_id!(raw)
        end
        MailboxPlace.move!(MailboxPlace::CATCH_ALL, current, uid)
      end
    end
end
