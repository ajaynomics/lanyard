# An admin lends the install's Claude sign-in to a self-serve workspace or one
# agent, any person's, and takes it back (install_sign_in): its agents then
# think on the install's Claude, with no sign-in or key of their own, which a
# self-serve workspace otherwise needs (Agent#can_think?). Only an admin reaches it (SubscriptionConsole).
class Subscriptions::LendingsController < ApplicationController
  include SubscriptionConsole

  def create
    borrower.update!(install_sign_in: true)
    borrower.is_a?(Agent) ? borrower.workspace.deliver_held_for_plan(borrower) : borrower.deliver_held_for_plan
    redirect_to subscriptions_path, status: :see_other, notice: "Lent the install’s Claude sign-in to #{borrower}."
  end

  def destroy
    borrower.update!(install_sign_in: false)
    redirect_to subscriptions_path, status: :see_other, notice: "#{borrower} no longer uses the install’s Claude sign-in."
  end

  private
    # One agent when it is named, else a workspace.
    def borrower
      @borrower ||= begin
        fields = params.expect(lending: %i[ workspace_id agent_id ])
        fields[:agent_id].present? ? Agent.find(fields[:agent_id]) : Workspace.find(fields[:workspace_id]) # tenancy-ok: an admin lends across the install
      end
    end
end
