module ApplicationCable
  # Turbo's stream names are signed, so nobody can subscribe to a stream they
  # were not given; the connection is also refused without a live sign-in
  # (Session) of a still admitted person.
  class Connection < ActionCable::Connection::Base
    identified_by :current_user

    def connect
      session = Session.live.find_by(id: cookies.signed[:session_id]) # tenancy-ok: the signed cookie names this browser's sign-in
      self.current_user = (session.user if session && Admission.admits?(session.email)) || reject_unauthorized_connection
    end
  end
end
