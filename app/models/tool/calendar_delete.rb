# Deletes an event (a repeating one's whole series) or a task. An event the
# agent organises and has guests on is cancelled with them too: a METHOD:CANCEL
# by mail (CalendarInvite, #261), since the calendar servers send nothing.
# A delete on one of the agent's own lists goes as its workspace's policy says:
# under Approve everything it runs unasked, under any other it asks. On any other list (shared with it, linked, read only, or one
# whose owner can't be told) it asks every time, even where everything is
# approved, as a connector's deletes do (McpServer::Google::EVERY_TIME). One
# that cancels with a guest outside the workspace asks on any list, as an
# outside message does (Tool::Inviting#even_approving_everything?).
class Tool::CalendarDelete < Tool
  include Tool::Calendar
  include Tool::Inviting
  include Tool::DeletePreview

  description "Delete an event or a task by its id. A repeating event goes whole, every occurrence. " \
    "Guests of an event you organise are emailed that it is cancelled, which asks the person first."
  argument :list, :string, pattern: Tool::Calendar::ID, description: "Its list, as calendar_lists names it."
  argument :id, :string, pattern: Tool::Calendar::ID
  asks :approval, even_approving_everything: true
  reaches_others

  # Every delete asks, not only one that mails someone (Tool::Inviting#asks).
  def asks = self.class.asks
  # Only on another's list, or one not known to be its own (Caldav::Combined#own_list?), read once per call,
  # or one that mails a guest outside the workspace.
  def even_approving_everything?
    return @even_approving_everything if defined?(@even_approving_everything)
    @even_approving_everything = mails_outside? || !(arguments["list"].present? && caldav.own_list?(arguments["list"]))
  end
  # One on a read-only list would fail, so it is refused before anyone is asked to allow it.
  def refusal = read_only_refusal(arguments["list"]) || super

  def preview = Summary.new(self).preview
  def approval_title(_arguments) = invocation.preview&.dig("title") || fallback_approval_title
  def self_serve_title(_arguments) = approval_title(_arguments)

  def approval_note(_arguments)
    guests = invocation.preview&.dig("guests") || recipients
    mailed = "#{guests_in_words(guests)} #{guests_take(guests)} an email from #{own_address} saying it is off, and their calendars take it away. " if guests.any?
    "#{mailed}Deleting it here cannot be undone."
  end

  # Its one recorded send is the cancellation (Dispatch).
  def self.dispatch_words(arguments)
    Dispatch::Words.new(noun: "cancellation", to: "the event's guests", excerpt: arguments["id"].to_s,
      provider: "the Sent folder of the account it went from", log: "the Sent folder for its Message-ID, or ask the guests")
  end

  def call(list:, id:)
    writable!(list)
    etag, calendar = caldav.item(list, id)
    invite = cancellation(calendar)
    caldav.delete(list, id, etag)
    { deleted: id, list: list, **(invite ? { cancelled: invitation(invite) } : {}) }
  rescue DurableAssistants::Caldav::Error => error
    raise Refusal, error.message
  end

  private
    def fallback_approval_title
      recipients.any? ? Tool::DeletePreview.quoted("Delete", event_name, fallback: "Delete this event", suffix: " and email a cancellation to #{guests_in_words}?") : Summary::FALLBACK_TITLE
    end

    # Built before the delete, from the event as it stands, and sent after it:
    # nothing is cancelled to the guests that is still in the calendar.
    def cancellation(calendar)
      event = calendar.events.find { it.recurrence_id.nil? } or return
      return unless CalendarInvite.organised_by?(event, own_address)
      CalendarInvite.cancelling(calendar, organizer: own_address, zone: zone).then { it if it.any? }
    end
end
