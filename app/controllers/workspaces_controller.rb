# Workspaces (docs/design/workspaces.md): Settings lists the person's, their
# own first. A person makes a shared one, named, and owns it. Each has its
# page, their personal one too, which its owner or an admin renames: a personal
# one's name, until given, is its person's. A member reads it and finds no way
# to rename it; anyone not in it finds no such workspace.
class WorkspacesController < ApplicationController
  # Settings lists them; a self-serve owner's own is her account, a Settings tab. A team one's page stands alone,
  # its header back to Workspaces at every width (beside Settings' sidebar there is no header).
  layout -> { action_name == "index" || (action_name == "show" && @workspace&.self_serve?) ? "settings" : "application" }
  # A self-serve owner has one workspace, her account: no list and no other.
  before_action(only: %i[ index new create ]) { raise ActiveRecord::RecordNotFound if Current.workspace.self_serve? }
  before_action :set_workspace, only: %i[ show destroy ]
  before_action :set_managed_workspace, only: %i[ edit update ]

  def index
    @workspaces = Current.user.workspaces.personal_first.includes(:memberships)
  end

  # Its page is a place in it: New agent starts there next.
  def show
    work_in @workspace
  end

  def new
    @workspace = Workspace.new
  end

  # Its maker owns it, and works in it from now on: the agents they make next are its.
  def create
    @workspace = Workspace.make(name: workspace_params[:name], owner: Current.user, source: Current.workspace)
    if @workspace.persisted?
      session[:workspace_id] = @workspace.id
      redirect_to @workspace, status: :see_other
    else
      render :new, status: :unprocessable_entity
    end
  end

  def edit
  end

  def update
    attributes = workspace_params
    if attributes.key?(:own_instruction_approval) && !Current.admin?
      raise ActiveRecord::RecordNotFound
    end
    attributes[:name] = attributes[:name].presence if attributes.key?(:name)
    if @workspace.update(attributes)
      redirect_to @workspace, status: :see_other
    else
      render :edit, status: :unprocessable_entity
    end
  end

  def destroy
    if @workspace.destroy_if_empty(by: Current.user, verified_email: Current.email,
        confirmation: params[:confirmation], confirm_name: params[:confirm_name])
      session.delete(:workspace_id) if session[:workspace_id] == @workspace.id
      redirect_to workspaces_path, notice: "Deleted #{@workspace.name}.", status: :see_other
    else
      redirect_to @workspace, alert: "Workspace not deleted. It must still be empty, and you must confirm its current name.", status: :see_other
    end
  end

  private
    def set_workspace
      @workspace = Current.user.workspaces.find(params[:id])
    end

    def set_managed_workspace
      @workspace = Current.user.managed_workspaces.find(params[:id])
    end

    def workspace_params = params.expect(workspace: [ :name, :own_instruction_approval ])
end
