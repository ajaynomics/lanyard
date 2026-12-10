# A sign-in on one browser or phone: who, with the verified email that signed
# in (Current.email), until sign-out ends it or LASTS passes without a visit.
# The browser holds only its signed id (Authentication), so a cookie copied
# or written back after sign-out finds no session.
class Session < ApplicationRecord
  LASTS = 30.days

  belongs_to :user

  scope :live, -> { where(updated_at: LASTS.ago..) }

  # The live session a request's cookie names, or nil.
  def self.from(request) = live.find_by(id: request.cookie_jar.signed[:session_id])

  # A visit starts its LASTS again; at most once an hour, so a busy page writes nothing.
  def visited = (touch if updated_at.before?(1.hour.ago))
end
