module Workspaces
  # A workspace's own model sign-ins and keys (Credential), for its owner
  # alone: its agents run on one before the install's, and never fall back to
  # the install's while one suits their model. A key is checked for its kind's
  # shape, sealed, and never shown back but for its last four characters
  # (`secret` is a filtered parameter). For anyone else it is not found.
  # One agent's own are on its page the same way (Agents::CredentialsController).
  class CredentialsController < ApplicationController
    # What a person can paste: a Claude sign-in (`claude setup-token`) or a
    # Claude API key. An OpenAI key waits until a real OpenAI call is proven.
    OFFERED = %w[ claude_sub anthropic_key ].freeze

    layout "settings"

    before_action :set_owner
    before_action { response.set_header("Cache-Control", "no-store") }

    def index
      @credential = Credential.new(kind: OFFERED.first)
    end

    # One of each kind: a second replaces the first.
    def create
      fields = params.expect(credential: %i[ kind secret ])
      kind = fields[:kind].presence_in(OFFERED)
      @credential = (@owner.credentials.find_by(kind: kind) if kind) || @owner.credentials.new(kind: kind)
      if @credential.update(name: Credential.named(kind).to_s, secret: { "key" => fields[:secret].to_s.strip })
        redirect_to [ @owner, :credentials ], status: :see_other, notice: saved(@credential)
      else
        render :index, status: :unprocessable_entity
      end
    end

    def destroy
      credential = @owner.credentials.find(params[:id])
      credential.destroy!
      redirect_to [ @owner, :credentials ], status: :see_other, notice: "Removed your #{credential.name}."
    end

    private
      def set_owner
        @owner = @workspace = Current.user.owned_workspaces.find(params[:workspace_id])
      end

      def saved(credential) = "Saved. Your assistants use your #{credential.name} from their next message."
  end
end
