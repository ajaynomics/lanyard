# A text to an agent's number that wasn't an answer to an approval text
# (ApprovalText::Reply): it reaches the agent's thread, by text
# (Conversation#receive), from whoever sent it, as an email does. From one of
# its workspace's members' confirmed phones (ApprovalPhone) it comes as that
# person's, named; from any other number, as that number's. A text to a
# number no agent has goes nowhere, and only its id is logged.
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
# saying who she is and where help is (HELPED), whether or not that number stopped, and reaches no thread. voip.ms keeps no opt-out list of its
# own on a plain number; its 10DLC guidance leaves STOP to the sender
# (voip.ms/blog/sms-registration, checked 7 Dec 2026), so this is the only one.
class Agent::IncomingText
  # The approved words, each text one SMS part of plain GSM-7 (Voipms.parts): é is
  # GSM-7, Ê is not, so only the word they send has it. STOP is answered in
  # the language of the word sent; START in both, English first, as two texts.
  FRENCH_STOPPED = "Plus de textos de ce numéro. Répondez START pour les réactiver.".freeze
  ENGLISH_STOPPED = "No more texts from this number. Reply START to get them again.".freeze
  # Every opt-out word, each the whole text (#keyword), with its reply in the word's language. The
  # FCC's reply words revoking consent (47 CFR 64.1200(a)(10)) are among them: stop, quit, end,
  # revoke, opt out, cancel, unsubscribe.
  STOPPED = [ "STOP", "STOPALL", "UNSUBSCRIBE", "CANCEL", "END", "QUIT", "REVOKE", "OPT OUT", "OPTOUT" ].index_with { ENGLISH_STOPPED }
    .merge("ARRET" => FRENCH_STOPPED, "ARRÊT" => FRENCH_STOPPED).freeze
  STOP = STOPPED.keys.freeze
  START = %w[ START UNSTOP ].freeze
  STARTED = [ "Texts from this number are back on. Reply STOP to end them.",
              "Les textos de ce numéro reprennent. Répondez ARRET pour y mettre fin." ].freeze
  # In the language of the word sent; each one GSM-7 SMS. %{app} is the install's name (APP__NAME).
  ENGLISH_HELPED = "%{app}: This is %{name}, an assistant. For help, email %{support}. Reply STOP to stop texts.".freeze
  FRENCH_HELPED = "%{app} : Ici %{name}, une assistante. Aide : %{support}. Répondez STOP pour ne plus recevoir de textos.".freeze
  HELPED = { "HELP" => ENGLISH_HELPED, "INFO" => ENGLISH_HELPED, "AIDE" => FRENCH_HELPED }.freeze

  def initialize(id:, received:, read_back: false)
    @id, @received, @read_back = id, received, read_back
  end

  # What Conversation#receive gave back, or nil when it went nowhere.
  def deliver
    agent = Agent.find_by(phone_number: @received.to) # tenancy-ok: a number belongs to one agent install-wide
    return ignored unless agent&.conversation
    return if stopped_or_started(agent) || helped(agent)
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

  private
    def answer_hint(agent, back)
      from = @received.from
      return "#{from} texted STOP, so you can't text them until they text START; answer another way if you can." if agent.texts_stopped?(from)
      # send_text reaches only a North American number (Workspace::Contact).
      return "#{from} can't be texted back, so answer another way if you can; ending your turn does not answer." unless Workspace::Contact.normalize(from)
      "To answer by text, use send_text to #{from}#{back ? ". Your final answer is texted back to #{from} unless you use send_text." : "; ending your turn does not answer."}"
    end

    # True for STOP or START alone: a change is recorded and confirmed once; a
    # repeat changes nothing. START from a number that never stopped is a text.
    def stopped_or_started(agent)
      word, from = keyword, @received.from
      if STOP.include?(word)
        confirm(agent, STOPPED.fetch(word)) if agent.stop_texts(from)
        true
      elsif START.include?(word) && agent.texts_stopped?(from)
        confirm(agent, STARTED) if agent.start_texts(from)
        true
      end
    end

    # True for HELP, INFO or AIDE alone: one text each time it is asked. voip.ms
    # may call back more than once for one text, even at once, so the reply
    # goes only from the worker whose row for this agent and id the database
    # takes (ReceivedText). STOP and START need none, as a repeat changes
    # nothing, and the thread takes each id once.
    def helped(agent)
      words = HELPED[keyword] or return false
      confirm(agent, format(words, app: DurableAssistants.config(:app, :name), name: agent.name, support: DurableAssistants.config(:app, :support_address))) if claimed?(agent)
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
      agent.text(to: @received.from, body: words) if agent.texts?
    rescue DurableAssistants::Voipms::Error, DurableAssistants::Voipms::Unconfirmed => error
      Rails.error.report(error, handled: true)
    end

    def member_of(workspace)
      ApprovalPhone.person_in(workspace, @received.from)
    end

    def ignored
      Rails.logger.info "Text #{@id} went nowhere: no agent has the number it was sent to"
      nil
    end
end
