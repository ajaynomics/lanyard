# A username made from an email, for someone given one rather than asked
# (SignUp): the email's front, without what follows a plus, in lowercase, with
# only what a username allows, so Marco.Smith+x@ is marcosmith. Taken or kept
# back, it goes on to marcosmith2, marcosmith3 and on.
class User::EmailHandle
  def initialize(email)
    @email = email.to_s
  end

  # The first free one, held to every check a claim is; none for an email with nothing a username allows.
  # Not yet another's former username too: users has no former_usernames until #943.
  def username
    return unless handle
    [ handle, *(2..99).map { "#{handle.first(28)}#{it}" } ].find { User.new(username: it).tap(&:validate).errors[:username].none? } # tenancy-ok: usernames are install-wide
  end

  private
    def handle
      @email.split("@").first.to_s.split("+").first.to_s.downcase.gsub(/[^a-z0-9-]/, "").gsub(/\A-+|-+\z/, "").first(30).presence
    end
end
