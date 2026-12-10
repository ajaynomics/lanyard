# Rings any number the install's voice agent names (docs/phone.md), through
# the voice gateway's call trigger. The install's owner chose no per-call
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
  NO_LINE = "This workspace has no phone line of its own, so no call was made."
  NO_TOKEN = "The call trigger's token file is missing, empty or unreadable, so no call was made."
  NEVER_AGAIN = "Not tried again."
  UNCERTAIN = "The phone may have rung, so whether the call reached anyone is unknown. #{NEVER_AGAIN}"
  # What the gateway's status means (its trigger's own contract, docs/phone.md).
  OUTCOMES = {
    202 => [ "carrier_answered", "The carrier answered the call. That alone doesn't show the person heard you, " \
      "or that sound went both ways. #{NEVER_AGAIN}" ],
    409 => [ "uncertain", "The gateway didn't connect the call: the line was busy, calls were closed, " \
      "or it rang and nobody answered. #{UNCERTAIN}" ],
    401 => [ "failed", "The gateway refused this install's token, so nothing was dialled. #{NEVER_AGAIN}" ],
    503 => [ "failed", "The gateway couldn't reach its phone system before dialling, so nothing was dialled. #{NEVER_AGAIN}" ],
    504 => [ "uncertain", "The gateway lost its phone system after asking it to dial. #{UNCERTAIN}" ]
  }.freeze
  # The trigger's codes, from its own table (the gateway's trigger.py, its status table): 400,
  # 404, 405 and 413 refuse the request before any phone-system call; 503 is a
  # failure before the dial was asked for (connect, banner or login); 504 one
  # after. Any status not named here is uncertain.
  REFUSED_BEFORE_DIALLING = [ 400, 404, 405, 413 ].freeze
  TRANSCRIPT = "The call's transcript, both sides, comes to this thread when it ends. " \
    "A call that brings back none of the other side's words has failed.".freeze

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

  # Any agent in a workspace with its own phone line (Workspace#phone_line),
  # with the trigger and its token's file set: a call goes out on that line or
  # not at all, never on the install's or another workspace's. Never a client
  # workspace's, whose words go only to the AI gateway (AiGateway), not to the
  # voice model.
  def self.available_to?(agent)
    voice = DurableAssistants.config(:voice)
    !AiGateway.client?(agent.workspace) && voice&.enabled == true &&
      voice.values_at(:call_trigger_url, :call_trigger_token_file).all?(&:present?) && agent.workspace.phone_line.present?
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
    raise Refusal, NO_LINE unless (line = Workspace.where(id: agent.workspace_id).pick(:phone_line)) # tenancy-ok: the calling agent's own workspace, read afresh
    raise Refusal, NO_TOKEN unless (token = DurableAssistants::CallTrigger.token)
    placed = OutboundCall.create!(invocation:, purpose:)
    # Before ringing, so a call ends after the hour whatever becomes of this
    # job: an error it doesn't expect, or a worker killed mid-ring (row 49).
    # A call closed or handed over below is already ended and reported, so
    # the job then changes nothing.
    OutboundCallReportJob.set(wait: OutboundCall::WAIT).perform_later(placed, give_up: true)
    outcome, note, transcript = ring(token, placed, line)
    if outcome == "failed"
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

    # The workspace's line, read when the call is made, so one taken away
    # since the call was asked for makes no call. The outcome, its note, and
    # whether a transcript will follow.
    def ring(token, placed, line)
      answer = DurableAssistants::CallTrigger.ring(DurableAssistants.config(:voice, :call_trigger_url), token, digits,
        line:, purpose: placed.purpose, call: placed.key)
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
