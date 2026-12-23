# Be sure to restart your server when you modify this file.

# Configure parameters to be partially matched (e.g. passw matches password) and filtered from the log file.
# Use this to limit dissemination of sensitive information.
# See the ActiveSupport::ParameterFilter documentation for supported notations and behaviors.
Rails.application.config.filter_parameters += [
  :passw, :passphrase, :email, :secret, :token, :code, :_key, :crypt, :salt, :certificate, :otp, :ssn, :cvv, :cvc,
  /\Astate\z/, /\Aerror_description\z/,
  "agent_setup.authorization", "agent_setup.instructions",
  # Why an admin opened someone's agent (Admin::Agents::ViewsController).
  "admin_view.reason",
  /\Aphone_number\z/,
  # Approvals by text: the person's mobile (Settings::ApprovalPhonesController).
  "approval_phone.number",
  # A text's words, sender and number in voip.ms's callback (TextWebhooksController).
  # Whole names: a partial "to" would filter all of a connector's parameters.
  /\A(?:message|from|to)\z/,
  # Telnyx TeXML signed S3 recording URLs are publicly open links; never log them.
  /\Arecording_?url\z/i,
  # A sign-in typed into a form for the vault (SignInLink, Tool::AskForSignIn):
  # its username, account, security answers and files are as private as its password.
  "sign_in.username", "sign_in.account", "sign_in.answers", "sign_in.files",
  :screenProof, :screenTarget, :saved_sign_in_check, :vault_item_id, :saved_site_origin, :vault_scope,
  # An OAuth app's client ID, in a sign-in's address too: one read from the
  # vault is never kept or logged (McpServer::VaultClient).
  /\Aclient_id\z/,
  # An OAuth callback's `state` (with its `code`, matched above) would let
  # whoever reads the log finish a connector's sign-in before its browser does.
  :state
]
