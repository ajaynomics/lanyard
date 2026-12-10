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

  # To its owner, the link to her export (WorkspaceExportJob), signed for her
  # alone, for a day.
  def export_ready(workspace)
    @workspace = workspace
    @url = export_url(workspace.generate_token_for(:export), **workspace.brand.url_options)
    domain = workspace.mail_domain
    mail to: workspace.owner.email, subject: "Your export of #{workspace} is ready",
      **{ from: domain&.app_from, delivery_method_options: domain&.delivery_options }.compact
  end
end
