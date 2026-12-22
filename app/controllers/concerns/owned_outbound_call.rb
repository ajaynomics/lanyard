# A placed call for its workspace's owner alone, a member's agent's too (User#agents); nil for anyone else.
# Signed out gets nil, not a sign-in, which would say a call is there.
module OwnedOutboundCall
  extend ActiveSupport::Concern

  included do
    allow_unauthenticated_access only: :show
    before_action :resume_session
  end

  private
    def owned_call
      return unless Current.user && Admission.admits?(Current.email)
      invocation = Current.user.invocations.joins(:outbound_call).find_by(outbound_calls: { id: params[:outbound_call_id] })
      invocation.outbound_call if invocation&.workspace&.owned_by?(Current.user)
    end
end
