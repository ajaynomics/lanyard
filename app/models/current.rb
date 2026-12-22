class Current < ActiveSupport::CurrentAttributes
  # The sign-in the request came with (Session), and who it is.
  attribute :session, :user
  # The workspace the request works in (User#workspace_for): every agent,
  # thread and what is in them is reached through it.
  attribute :workspace
  # The account that workspace belongs to, nil for one with none (#840).
  # Rails resets both after every request and job.
  attribute :account
  # The verified email that signed in. It is the user's own, except where an
  # install has an owner (ACCESS__OWNER_EMAIL), whom everyone signs in as:
  # admission and the admins' console go by who signed in, not by the owner.
  attribute :email
  # Keep the layout and the sidebar on the same snapshot as cards expire.
  attribute :needs_you
  # Where the request came from, as the proxy says (PhoneNumberOrder::Place),
  # for a number near the person.
  attribute :place

  def admin? = Admission.admin?(email)

  def workspace=(workspace)
    super
    self.account = workspace&.account
  end
end
