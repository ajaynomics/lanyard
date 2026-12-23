# Rings any number an agent names (docs/phone.md), through the voice
# gateway's call trigger, from the agent's own number. The install's owner chose no per-call
# approval and no list of numbers: the number is checked only as data, an
# international number's digits, which go to the gateway and nothing else.
# None is ever made twice: a call that may have rung is "uncertain", never
# tried again. It runs in the job role (effect :external, InvocationCallJob),
# never inline in a request. The gateway runs the call on the purpose the
# agent gives, and posts its transcript back (OutboundCall), which comes to
# this thread when the call ends.
class Tool::PlaceCall < Tool
  # E.164: an optional +, then 7 to 15 digits, the country code first (never 0).
  NUMBER = /\A\+?([1-9][0-9]{6,14})\z/
  NO_NUMBER = "This assistant has no phone number of its own, so no call was made."
  NO_CALLS = "This assistant's phone number can't place calls yet, so no call was made."
  NO_TOKEN = "The call trigger's token file is missing, empty or unreadable, so no call was made."
  NEVER_AGAIN = "Not tried again."
  UNCERTAIN = "The phone may have rung, so whether the call reached anyone is unknown. #{NEVER_AGAIN}"
  DO_NOT_DIAL = "That number is on the do-not-call list. Don't try it again."
  # What the gateway's status means (its trigger's own contract, docs/phone.md). A 202 is the phone system's Originate
  # succeeding on its Local channel, which its own answering channel does too: no carrier reports a pickup to Core, so
  # it is said to be connected and no more (the proof call).
  OUTCOMES = {
    202 => [ "connected", "The gateway's phone system reports the call connected. No carrier reported that anyone came on the line: " \
      "the phone system can connect a call to itself, so whether a person heard you, or sound went both ways, is unknown. #{NEVER_AGAIN}" ],
    409 => [ "uncertain", "The gateway didn't connect the call: the line was busy, calls were closed, " \
      "or it rang and nobody answered. #{UNCERTAIN}" ],
    401 => [ "failed", "The gateway refused this install's token, so nothing was dialled. #{NEVER_AGAIN}" ],
    403 => [ "do_not_dial", DO_NOT_DIAL ],
    503 => [ "failed", "The gateway couldn't reach its phone system before dialling, so nothing was dialled. #{NEVER_AGAIN}" ],
    504 => [ "uncertain", "The gateway lost its phone system after asking it to dial. #{UNCERTAIN}" ]
  }.freeze
  # The trigger's codes, from its own table (the gateway's trigger.py, its status table): 400,
  # 404, 405 and 413 refuse the request before any phone-system call; 503 is a
  # failure before the dial was asked for (connect, banner or login); 504 one
  # after. Any status not named here is uncertain.
  REFUSED_BEFORE_DIALLING = [ 400, 404, 405, 413 ].freeze
  # A self-serve assistant's outbound minutes a UTC month. Each call is granted what is left
  # (max_seconds), which the bridge hangs up at; with none left, no call until the 1st.
  MONTHLY_MINUTES = 120
  # The most one call is granted: the gateway's own limit for a call (its trigger takes max_seconds 1..1200).
  CALL_SECONDS = 1_200
  NO_RATE = "Calls to that number's country aren't available from this assistant, so no call was made."
  # A self-serve call to a country config/voice.yml has no rate for (OutboundCall.country): there is no default.
  class NoRate < Tool::Refusal
    def initialize(message = NO_RATE) = super
  end
  LINE_BUSY = "Another call is still under way. Try again when it ends."
  # One call at a time in the install's single call slot, whichever agent's number it is from: another while a call is under way
  # (OutboundCall.under_way) in any workspace. It names nothing of that call.
  class LineBusy < Tool::Refusal
    def initialize(message = LINE_BUSY) = super
  end
  # A number the gateway never dials: its trigger answers 403 (Refused: do_not_dial) before the bridge is told or
  # anything is dialled. The call is closed as not dialled, so it gives its grant back and frees
  # the call slot.
  class DoNotDial < Tool::Refusal
    def initialize(message = DO_NOT_DIAL) = super
  end
  TRANSCRIPT = "The call's transcript, both sides, comes to this thread when it ends. " \
    "A call that brings back none of the other side's words has failed, unless it says you left your message on voicemail: " \
    "then whether anyone has heard it is unknown.".freeze

  description "Phone a number. The gateway rings it and connects you at once; " \
    "a call is never tried again, whatever its result."
  argument :number, :string, pattern: "^\\+?[1-9][0-9]{6,14}$",
    description: "The number in international form, country code first, 7 to 15 digits, no spaces, as +442071838750 or 15555550123."
  argument :purpose, :string, min_length: 1, max_length: 2_000,
    description: "Who you are calling and why: what to say, what to ask, and what not to agree to. " \
      "The voice on the call knows only this."
  # A call reaches someone else, so the normal policy asks first; an install or
  # workspace that approves everything doesn't.
  asks :approval
  reaches_others
  effect :external

  # Any agent with a number of its own on a carrier that places calls
  # (Agent#calls?: voip.ms, not yet Telnyx), with the trigger and its token's
  # file set: a call goes out from that number or not at all, never from its
  # workspace's line (Workspace#phone_line), the install's, or another agent's
  # (13 Dec 2026: "calls should go through whichever provider controls the number, as that number"). Never a client workspace's, whose words go
  # only to the AI gateway (AiGateway), not to the voice model.
  def self.available_to?(agent)
    voice = DurableAssistants.config(:voice)
    !AiGateway.blocks_openai_voice?(agent) && voice&.enabled == true &&
      voice.values_at(:call_trigger_url, :call_trigger_token_file).all?(&:present?) && agent.calls?
  end

  # A job run again after its worker died mid-call would ring again.
  def self.start_once? = true

  def permitted? = self.class.available_to?(agent)

  def recipients = [ arguments["number"] ]

  # Checked where the request lands (web), which has no bearer: so only the
  # number here. The job, which holds the token, checks it in #call.
  def refusal
    "#{arguments["number"].to_s.inspect} is not a phone number in international form." unless digits
  end

  def call(number:, purpose:)
    raise Refusal, refusal if refusal
    line = own_line
    raise Refusal, NO_TOKEN unless (token = DurableAssistants::CallTrigger.token)
    raise NoRate if agent.workspace.self_serve? && !priced?
    # Unlocked: two calls asked for at the same moment can both pass, and the gateway's cap on calls at once
    # (OUTBOUND_MAX_CONCURRENT) then turns one away (409).
    raise LineBusy if OutboundCall.under_way.exists? # tenancy-ok: the install's single call slot, whichever workspace's call holds it
    # A new number counts against a self-serve workspace's daily cap on new recipients, as a text's or an email's
    # does; past it, refused. A self-serve workspace's lock is held while the call's minutes are granted,
    # so two calls at once can't both be granted the same minutes; a refusal undoes the reservation too.
    placed = Workspace::OutboundContact.reserve(agent.workspace, recipients) do
      grant = granted_seconds
      raise Refusal, Conversation::Failure.monthly_limit if grant&.zero?
      OutboundCall.create!(invocation:, purpose:, from_number: line, max_seconds: grant)
    end
    # Before ringing, so a call ends after the hour whatever becomes of this
    # job: an error it doesn't expect, or a worker killed mid-ring.
    # A call closed or handed over below is already ended and reported, so
    # the job then changes nothing.
    OutboundCallReportJob.set(wait: OutboundCall::WAIT).perform_later(placed, give_up: true)
    outcome, note, transcript = ring(token, placed, line)
    if outcome == "do_not_dial"
      placed.close(note)
      raise DoNotDial
    elsif outcome == "failed"
      placed.close(note)
      { call: outcome, number: digits, note: note }
    elsif transcript == false # only the gateway saying so: a call cut off after it was sent may yet bring one
      placed.live
      { call: outcome, number: digits, note: note }
    else
      { call: outcome, number: digits, note: note, transcript: TRANSCRIPT }
    end
  end

  private
    def digits = NUMBER.match(arguments["number"].to_s)&.[](1)

    # What is left of a self-serve assistant's MONTHLY_MINUTES this UTC month, in seconds, after its calls' lengths
    # and the grants of those still under way (OutboundCall#counted_seconds), at most CALL_SECONDS; nil outside
    # self-serve, which has no cap.
    def granted_seconds
      return unless agent.workspace.self_serve?
      used = agent.outbound_calls.where(created_at: Time.current.utc.beginning_of_month..).counted_seconds
      ((MONTHLY_MINUTES * 60) - used).clamp(0, CALL_SECONDS)
    end

    def priced? = DurableAssistants.config(:voice, :outbound_rates).key?(OutboundCall.country(digits)&.to_sym)

    # The agent's own number, country code first, read when the call is made,
    # so one taken away, or moved to a carrier that can't call, since the call
    # was asked for makes no call.
    def own_line
      number = Agent.where(id: agent.id).pick(:phone_number) # tenancy-ok: the calling agent's own number, read afresh
      raise Refusal, NO_NUMBER unless number
      raise Refusal, NO_CALLS unless Agent.carrier_for(number).calls?(agent.voipms_account)
      "1#{number}"
    end

    # The outcome, its note, and whether a transcript will follow.
    def ring(token, placed, line)
      answer = DurableAssistants::CallTrigger.ring(DurableAssistants.config(:voice, :call_trigger_url), token, digits,
        line:, purpose: placed.purpose, call: placed.key, **{ max_seconds: placed.max_seconds }.compact)
      [ *outcome(answer.status), answer.transcript ]
    rescue DurableAssistants::CallTrigger::NotSent => error
      [ "failed", "Couldn't reach the gateway (#{error.message}), so nothing was dialled. #{NEVER_AGAIN}" ]
    rescue DurableAssistants::CallTrigger::Unknown => error
      [ "uncertain", "The request was sent, then cut off or timed out (#{error.message}). #{UNCERTAIN}" ]
    end

    def outcome(status)
      OUTCOMES.fetch(status) do
        if status.in?(REFUSED_BEFORE_DIALLING)
          [ "failed", "The gateway turned the request away (HTTP #{status}) before dialling, so nothing was dialled. #{NEVER_AGAIN}" ]
        else
          [ "uncertain", "The gateway answered HTTP #{status} after the request was sent. #{UNCERTAIN}" ]
        end
      end
    end
end
