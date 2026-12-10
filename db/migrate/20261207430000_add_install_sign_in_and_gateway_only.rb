class AddInstallSignInAndGatewayOnly < ActiveRecord::Migration[8.2]
  def change
    # Lent the install's Claude sign-in by an admin: its agents think on it with no credential of their own (Agent#can_think?).
    add_column :workspaces, :install_sign_in, :boolean, default: false, null: false
    add_column :agents, :install_sign_in, :boolean, default: false, null: false
    # A client workspace an admin chose, beside GATEWAY__WORKSPACE_IDS: its agents use only the gateway's models (AiGateway).
    add_column :workspaces, :gateway_only, :boolean, default: false, null: false
  end
end
