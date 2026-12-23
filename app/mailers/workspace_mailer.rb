# Tells an invited email that it may now sign in, and where the workspace is.
# Where the workspace has its own mail domain, it comes from there, through
# that domain's server, as its agents' notices do (Workspace::MailDomain); a
# vault that can't be read then is tried again (MailDeliveryJob), never sent
# the install's way.
class WorkspaceMailer < ApplicationMailer
  def invitation(invitation)
    @invitation = invitation
    @url = workspace_url(invitation.workspace, **invitation.workspace.brand.url_options)
    domain = invitation.workspace.mail_domain
    mail to: invitation.email, subject: "#{invitation.inviter} invited you to #{invitation.workspace}",
      **{ from: domain&.app_from, delivery_method_options: domain&.delivery_options }.compact
  end

  # To one install admin, an invitation waiting for one (Workspace::Invitation#ask_admins): who invited whom, and the way to
  # Settings > Invitations, where Approve is. From the install: who comes in is the install's to decide.
  def invitation_waiting(invitation, to:)
    @invitation = invitation
    @url = settings_invitations_url
    mail to: to, subject: "Approve #{invitation.inviter}’s invitation to #{invitation.workspace}"
  end

  # To its owner, the link to her export (WorkspaceExportJob), signed for her
  # alone, for a day.
  def export_ready(workspace)
    return unless workspace.export_ready?
    @workspace = workspace
    @url = export_url(workspace.generate_token_for(:export), **workspace.brand.url_options)
    domain = workspace.mail_domain
    mail to: workspace.owner.email, subject: "Your export of #{workspace} is ready",
      **{ from: domain&.app_from, delivery_method_options: domain&.delivery_options }.compact
  end

  # To its owner, an agent's connect link (Tool::LinkToConnect), from the install, never from the agent's own mailbox.
  # Her onboarding follow-up, for an owner with no confirmed cell (Agent::Onboarding#nudge!).
  def onboarding_nudge(workspace, subject:, body:, expires_at: nil)
    return if expires_at&.past?
    domain = workspace.mail_domain
    mail(to: workspace.owner.email, subject: subject, **{ from: domain&.app_from, delivery_method_options: domain&.delivery_options }.compact) do
      it.text { render plain: "#{body}\n" }
    end
  end

  # Held past its time (MailDeliveryJob), the link opens nothing, so it isn't sent.
  def connect_link(workspace, link, subject:, expires_at: nil)
    return if expires_at&.past?
    domain = workspace.mail_domain
    mail(to: workspace.owner.email, subject: subject, **{ from: domain&.app_from, delivery_method_options: domain&.delivery_options }.compact) do
      it.text { render plain: "#{link}\n" }
    end
  end
end
