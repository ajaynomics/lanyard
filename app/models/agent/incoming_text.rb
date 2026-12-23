# A text to an agent's number that wasn't an answer to an approval text
# (ApprovalText::Reply): it reaches the agent's thread, by text
# (Conversation#receive), from whoever sent it, as an email does. From one of
# its workspace's members' confirmed phones (ApprovalPhone) it comes as that
# person's, named; from any other number, as that number's. A text to a
# number no agent has goes nowhere, warns in the log, and reports an error with
# only its id and the number's last four digits.
#
# Anyone can text, and a text's sender can be forged, so every text comes
# marked untrusted, as every outside message does, and what the agent would
# do with it still asks first: only a reply with the approval text's code,
# from the person's confirmed phone, allows anything.
# One read back from voip.ms by its id, not taken from its callback's words,
# is marked so on its answer back: only such a text from the owner's phone
# approves the reminder it asks for (Conversation#owners_text).
# Her final words go back by text, unasked, to her own people alone
# (Conversation::AnswerBack): a member, or a number routed to her.
#
# A text that is only an opt-out word (STOPPED: STOP, STOPALL, UNSUBSCRIBE,
# CANCEL, END, QUIT, REVOKE, OPT OUT, ARRET, ARRÊT), in any case and with its
# closing punctuation and spaces aside, stops her texting that number; within a
# sentence it is an ordinary text. START or UNSTOP, read the same way, turns it back on: each says so once by text and
# reaches no thread (Agent#stop_texts). HELP, INFO or AIDE, read the same way, gets one text each time,
# saying whose assistant she is and where help is (HELPED), whether or not that number stopped, and reaches no thread. voip.ms keeps no opt-out list of its
# own on a plain number; its 10DLC guidance leaves STOP to the sender
# (voip.ms/blog/sms-registration, checked 7 Dec 2026), so there this is the only one.
# A carrier that answers the opt-out and opt-in words itself (Telnyx, answers_opt_outs?)
# gets no reply from the app for them: the stop or start is recorded only where it
# marked the text (Voipms::Received#answered), and an unmarked word is an ordinary text.
#
# One text a carrier hands over twice, each time under an id of its own, is one
# text: the same words from the same number within ReceivedText::COPY_WINDOW,
# with no text of hers to it between, go nowhere, keywords included
# (ReceivedText.claim_words). A delivery that fails gives its claim back, so the
# retry of its id is not taken for a copy.
class Agent::IncomingText
  class UnassignedNumber < StandardError; end
  # The approved words, each text one SMS of plain GSM-7 (Voipms.sms?): é is
  # GSM-7, Ê is not, so only the word they send has it. STOP is answered in
  # the language of the word sent; START sends one compliant GSM-7 SMS carrying
  # all five 10DLC Code 611 disclosures (brand, HELP, STOP, frequency, rates).
  FRENCH_STOPPED = "%{app}: plus de textos de ce numéro. Répondez START pour les réactiver. Aide : %{support}".freeze
  ENGLISH_STOPPED = "%{app}: you won't get more texts from this number. Reply START to get them again. Help: %{support}".freeze
  # Every opt-out word, each the whole text (#keyword), with its reply in the word's language. The
  # FCC's reply words revoking consent (47 CFR 64.1200(a)(10)) are among them: stop, quit, end,
  # revoke, opt out, cancel, unsubscribe.
  STOPPED = [ "STOP", "STOPALL", "UNSUBSCRIBE", "CANCEL", "END", "QUIT", "REVOKE", "OPT OUT", "OPTOUT" ].index_with { ENGLISH_STOPPED }
    .merge("ARRET" => FRENCH_STOPPED, "ARRÊT" => FRENCH_STOPPED).freeze
  STOP = STOPPED.keys.freeze
  START = %w[ START UNSTOP ].freeze
  STARTED = [ "%{app}: texts from this number are back on. Msg frequency varies. " \
    "Msg & data rates may apply. Reply HELP for help, STOP to opt out." ].freeze
  # A Telnyx number's own messaging profile answers its stop and start words itself, one text
  # per word, by the sender's country (Telnyx.give_profile): filled in by .fill. Every
  # filed stop word blocks, in each country; HELP has no rule, so it stays the app's (HELPED).
  FILED_STOP = %w[ STOP STOPALL UNSUBSCRIBE CANCEL END QUIT REVOKE OPTOUT ARRET ].freeze
  TELNYX_RULES = [
    { op: "stop", country_code: "CA", keywords: FILED_STOP,
      resp_text: "%{app}: no more texts from this number. Reply START to resume. Plus de textos de ce numéro. Répondez START pour les réactiver. Help/Aide: %{support}" },
    { op: "stop", country_code: "US", keywords: FILED_STOP, resp_text: ENGLISH_STOPPED },
    { op: "start", country_code: "CA", keywords: START, resp_text: STARTED.first },
    { op: "start", country_code: "US", keywords: START, resp_text: STARTED.first }
  ].freeze
  # In the language of the word sent; each one GSM-7 SMS. %{app} is the install's name (APP__NAME), %{site} its address's host.
  # In English, one of the people she works for (ApprovalPhone) is told she is theirs, and how often she texts.
  OWNERS_HELPED = "%{app}: texts from your assistant at %{site}. Help: %{support}. Msg frequency varies. " \
    "Msg & data rates may apply. Reply STOP to opt out.".freeze
  ENGLISH_HELPED = "%{app}: texts from an assistant at %{site}, for someone you deal with. Help: %{support}. " \
    "Msg & data rates may apply. Reply STOP to opt out.".freeze
  FRENCH_HELPED = "%{app} : Ici %{name}, une assistante. Aide : %{support}. Répondez STOP pour ne plus recevoir de textos.".freeze
  HELPED = { "HELP" => ENGLISH_HELPED, "INFO" => ENGLISH_HELPED, "AIDE" => FRENCH_HELPED }.freeze
  # EXPORT, or EXPORTER in French, from her owner's confirmed cell: where her export's link goes, by
  # email where the install sends mail (WorkspaceExportJob), and always in Settings (workspaces/_export).
  # In French to French words; the screen's labels stay as she sees them, in English.
  EXPORTED = {
    "EXPORT" => { mail: "%{app}: your export is on its way. We will email you a link. It also shows in Settings, under Your data. It works for 24 hours once you sign in.",
      page: "%{app}: your export is on its way. Its link will show in Settings, under Your data, for 24 hours." }.freeze,
    "EXPORTER" => { mail: "%{app}: votre exportation est en cours. Le lien arrive par courriel et dans Settings, sous Your data. Valide 24 h, connexion requise.",
      page: "%{app}: votre exportation est en cours. Le lien sera dans Settings, sous Your data, valide 24 h." }.freeze
  }.freeze

  def self.fill(words, name: nil)
    format(words, app: DurableAssistants.config(:app, :name), name:, site: URI(DurableAssistants.config(:app, :url).to_s).host,
      support: DurableAssistants.config(:app, :support_address))
  end

  # Single source of truth for the filed Telnyx 10DLC campaign messages
  # (optinMessage, optoutMessage, helpMessage) and the initial welcome MT.
  def self.telnyx_campaign_messages
    {
      optin_message: fill(STARTED.sole),
      optout_message: fill(ENGLISH_STOPPED),
      help_message: fill(OWNERS_HELPED),
      welcome_opt_in: fill(Agent::Welcome::OPT_IN)
    }
  end

  def initialize(id:, received:, read_back: false)
    @id, @received, @read_back = id, received, read_back
  end

  # What Conversation#receive gave back, or nil when it went nowhere.
  def deliver
    agent = Agent.find_by(phone_number: @received.to) # tenancy-ok: a number belongs to one agent install-wide
    return if !agent && kept_on_spare
    return ignored unless agent&.conversation
    return copied unless (claim = ReceivedText.claim_words(agent, @received))

    taken(agent)
  rescue StandardError
    give_back(claim)
    raise
  end

  private
    def taken(agent)
      return if stopped_or_started(agent) || helped(agent) || exported(agent)
      # Its owner's cell confirmed by texting the code /setup shows: the hello answers it (Agent::Welcome).
      # Only a text read back from voip.ms by its id, as for an approval text (ApprovalText), since a
      # callback's words could be anyone's: an agent on its own voip.ms account, never read back, can't.
      return if @read_back && ApprovalPhone.confirm_by_text(agent, from: @received.from, body: @received.body)

      member = member_of(agent.workspace)
      # Its first answer may wait on a fresh Sprite; the person hears why, once.
      agent.conversation.text_setting_up(to: @received.from) if member
      back = Conversation::AnswerBack.to(agent, "Text", @received.from)&.then { @read_back ? it.merge("read_back" => true) : it }
      agent.conversation.receive(@received.body, from: member&.name || @received.from, via: "Text", sent_at: @received.at,
        from_person: member.present?, request_id: "text:#{agent.id}:#{@id}", answer_back: back,
        answer: answer_hint(agent, back))
    end

    # Its own failure is what is raised: one in giving the claim back is only reported.
    def give_back(claim)
      claim&.give_back
    rescue StandardError => error
      Rails.error.report(error, handled: true)
    end

    # A copy of a text taken within the window: logged by its id alone, never its words or numbers.
    def copied
      Rails.logger.info "Text #{@id} dropped: a copy of one taken within #{ReceivedText::COPY_WINDOW.inspect}"
      nil
    end

    def answer_hint(agent, back)
      from = @received.from
      return "#{from} texted STOP, so you can't text them until they text START; answer another way if you can." if agent.texts_stopped?(from)
      return "You can't text #{from} back yet, so answer another way if you can; ending your turn does not answer." if agent.texts_held?
      # send_text reaches only a North American number (Workspace::Contact).
      return "#{from} can't be texted back, so answer another way if you can; ending your turn does not answer." unless Workspace::Contact.normalize(from)
      "To answer by text, use send_text to #{from}#{back ? ". Your final answer is texted back to #{from} unless you use send_text." : "; ending your turn does not answer."}"
    end

    # True for STOP or START alone: a change is recorded and confirmed once; a
    # repeat changes nothing. START from a number that never stopped is a text.
    # STOP or START to a number no agent has: kept with the number, for the agent who
    # takes it next (PhoneNumberOrder.keep_stops). No one answers; it texts nothing.
    def kept_on_spare
      kind = opt(Agent.carrier_for(@received.to)) or return
      if kind == :stop
        PhoneNumberOrder.keep_stops(@received.to, [ @received.from ])
        Agent.find_by(phone_number: @received.to)&.take_stops # tenancy-ok: a number belongs to one agent install-wide, given it since
        return true
      end

      PhoneNumberOrder.holding(@received.to).each { it.start_texts(@received.from) }.any?
    end

    # A carrier that answers the opt-out words itself (Telnyx) is only recorded, by its own mark.
    def stopped_or_started(agent)
      from, answers = @received.from, agent.carrier.answers_opt_outs?
      case opt(agent.carrier)
      when :stop
        confirm(agent, self.class.fill(STOPPED.fetch(keyword))) if agent.stop_texts(from) && !answers
        true
      when :start
        # Where the carrier answered START itself, it reaches no thread either way.
        return answers unless agent.texts_stopped?(from)
        confirm(agent, STARTED.map { self.class.fill(it) }) if agent.start_texts(from) && !answers
        true
      end
    end

    # :stop, :start or nil: by the carrier's own mark where it answers these words
    # (Telnyx's autoresponse_type), else by the word sent (#keyword).
    def opt(carrier)
      return { "STOP" => :stop, "START" => :start }[@received.answered.to_s.upcase] if carrier.answers_opt_outs?
      word = keyword
      (:stop if STOP.include?(word)) || (:start if START.include?(word))
    end

    # True for HELP, INFO or AIDE alone: one text each time it is asked. voip.ms
    # may call back more than once for one text, even at once, so the reply
    # goes only from the worker whose row for this agent and id the database
    # takes (ReceivedText). STOP and START need none, as a repeat changes
    # nothing, and the thread takes each id once.
    def helped(agent)
      words = HELPED[keyword] or return false
      words = OWNERS_HELPED if words == ENGLISH_HELPED && member_of(agent.workspace)
      confirm(agent, self.class.fill(words, name: agent.name)) if claimed?(agent)
      true
    end

    # True for EXPORT or EXPORTER alone from the workspace owner's confirmed cell, as voip.ms lists it or
    # Telnyx signed it (Conversation#owners_text): a callback's words could name any number. Her export
    # starts as its button starts it (Workspaces::ExportsController), once for each text (claimed?), and
    # one text says where its link goes, unless that cell texted STOP. Anyone else's is a text for the thread.
    def exported(agent)
      words = EXPORTED[keyword] or return false
      workspace = agent.workspace
      return false unless @read_back && workspace.owned_by?(member_of(workspace))
      return true unless claimed?(agent)

      WorkspaceExportJob.perform_later(workspace)
      confirm(agent, self.class.fill(words.fetch(ApplicationMailer.delivers? ? :mail : :page))) unless agent.texts_stopped?(@received.from)
      true
    end

    # In a savepoint of its own, so a refused row leaves any outer transaction usable (PostgreSQL).
    def claimed?(agent)
      ReceivedText.transaction(requires_new: true) { agent.received_texts.create!(sms_id: @id.to_s) }
      true
    rescue ActiveRecord::RecordNotUnique
      false
    end

    # The whole text as a keyword: any case, its closing punctuation and spaces aside, inner spaces single.
    def keyword = @received.body.to_s.upcase.sub(/[[:punct:][:space:]]+\z/, "").squish

    def confirm(agent, words)
      agent.text(to: @received.from, body: words, because: :reply) if agent.texts_out?
    rescue DurableAssistants::Carrier::Error, DurableAssistants::Carrier::Unconfirmed => error
      Rails.error.report(error, handled: true)
    end

    def member_of(workspace)
      ApprovalPhone.person_in(workspace, @received.from)
    end

    def ignored
      digits = @received.to.to_s.gsub(/\D/, "")
      last_four = digits.length > 4 ? digits.last(4) : nil
      tail = last_four ? " ending in #{last_four}" : ""
      Rails.logger.warn "Text #{@id} went nowhere: no agent has the number#{tail}"
      Rails.error.report UnassignedNumber.new("Inbound text to unassigned number"), handled: true, severity: :warning,
        context: { sms_id: @id.to_s, to_last_four: last_four }.compact
      nil
    end
end
