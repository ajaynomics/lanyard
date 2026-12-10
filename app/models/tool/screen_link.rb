# How an agent shows its owner its screen over the thread, by text or email,
# when only they can do a step there or they ask to see it: a code a site
# sends them, a choice. A link signed for that one person, for ten minutes,
# to the screen page they could open signed in (ScreenLinksController).
# Anyone else, or later, is refused. The agent sends it on itself; it opens
# nothing without a sign-in.
#
# Short enough to text whole (at most 70 characters on a live install), and bare,
# as phones and mail link a bare address: a SignedToken for the thread and
# its person.
class Tool::ScreenLink < Tool
  LASTS = 10.minutes

  description "Get a link for the person who owns you to see your computer's screen live and type on it. " \
    "When they ask to see or watch your screen, send them this link, not a screenshot. It works only for them, " \
    "signed in, for 10 minutes. Send it to them yourself, in your reply or a text."

  def self.purpose(person) = "screen_for_#{person.id}"

  def self.token(conversation, person) = SignedToken.generate(purpose(person), conversation.id, expires_in: LASTS)

  # The id of the thread `token` was made for `person`, while it lasts; nil for any other.
  def self.conversation_id(token, person) = SignedToken.verify(token, purpose(person))

  # The person a live `token` was made for: the owner of its thread's workspace, as #call signs it. Nil for a link
  # that lapsed or was changed. Read only to tell anyone else the link is not theirs (ScreenLinksController).
  def self.owner(token)
    owner = Conversation.find_by(id: SignedToken.id(token))&.agent&.workspace&.owner # tenancy-ok: the link's own thread, read only to name whom it was signed for
    owner if owner && conversation_id(token, owner)
  end

  def call(**)
    owner = agent.workspace.owner
    raise Refusal, "You have no screen to show right now." unless conversation.screen?(person: owner)
    path = Rails.application.routes.url_helpers.screen_link_path(self.class.token(conversation, owner))
    { link: URI.join(DurableAssistants.config(:app, :url).to_s, path).to_s.sub(%r{\Ahttps?://}, ""),
      expiresAt: LASTS.from_now.iso8601 }
  end
end
