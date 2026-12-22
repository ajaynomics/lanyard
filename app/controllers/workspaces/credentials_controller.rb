module Workspaces
  # A workspace's own model sign-ins and keys (Credential), for its owner
  # alone: its agents run on one before the install's, and never fall back to
  # the install's while one suits their model. A key is checked for its kind's
  # shape, sealed, and never shown back but for its last four characters
  # (`secret` is a filtered parameter). For anyone else it is not found.
  # One agent's own are on its page the same way (Agents::CredentialsController).
  class CredentialsController < ApplicationController
    # What a person can paste: a Claude sign-in (`claude setup-token`), a
    # Claude API key, or an AI gateway's address and key. An OpenAI key waits
    # until a real OpenAI call is proven.
    OFFERED = %w[ claude_sub anthropic_key gateway ].freeze

    layout "settings"

    before_action :set_owner
    before_action { response.set_header("Cache-Control", "no-store") }

    def index
      @credential = Credential.new(kind: OFFERED.first)
    end

    # One of each kind: a second replaces the first, as a new row, so the
    # kind saved last runs a model more than one suits (Credential.thinking).
    # A refused one replaces nothing: the old row is removed only in the same
    # transaction that saves the new one.
    def create
      fields = params.expect(credential: %i[ kind secret base_url ])
      kind = fields[:kind].presence_in(OFFERED)
      @credential = @owner.credentials.new(kind: kind, name: Credential.named(kind).to_s, secret: secret_from(fields, kind))
      if replace(@credential)
        @credential.refresh_gateway_models! if @credential.gateway?
        redirect_to [ @owner, :credentials ], status: :see_other, notice: saved(@credential)
      else
        render :index, status: :unprocessable_entity
      end
    end

    def refresh
      credential = @owner.credentials.find(params[:id])
      raise ActiveRecord::RecordNotFound unless credential.gateway?
      credential.refresh_gateway_models!
      notice = credential.gateway_models_fetched? ? "Refreshed models from your gateway." : "Couldn’t refresh models from your gateway; using the default models."
      redirect_to [ @owner, :credentials ], status: :see_other, notice: notice
    end

    def destroy
      credential = @owner.credentials.find(params[:id])
      credential.destroy!
      redirect_to [ @owner, :credentials ], status: :see_other, notice: "Removed your #{credential.phrase}."
    end

    private
      def set_owner
        @owner = @workspace = Current.user.owned_workspaces.find(params[:workspace_id])
      end

      def replace(credential)
        Credential.transaction do
          @owner.credentials.where(kind: credential.kind).destroy_all if credential.kind
          credential.save || raise(ActiveRecord::Rollback)
        end
      end

      # A gateway's address is sealed with its key; no other kind has one.
      def secret_from(fields, kind)
        { "key" => fields[:secret].to_s.strip, "base_url" => (fields[:base_url].to_s.strip if kind == "gateway") }.compact
      end

      def saved(credential) = credential.saved
  end
end
