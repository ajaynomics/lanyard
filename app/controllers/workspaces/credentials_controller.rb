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
    # transaction that saves the new one. A gateway is asked with the new key
    # first, and saved with the models it listed (Credential#gateway_refusal).
    def create
      fields = params.expect(credential: %i[ kind secret base_url ])
      kind = fields[:kind].presence_in(OFFERED)
      @credential = @owner.credentials.new(kind: kind, name: Credential.named(kind).to_s, secret: secret_from(fields, kind))
      if shaped?(@credential) && gateway_takes?(@credential) && replace(@credential)
        redirect_to return_path, status: :see_other, notice: saved(@credential)
      elsif returning_to_setup?
        redirect_to setup_path(anchor: "setup_ai"), status: :see_other,
          alert: @credential.errors.full_messages.to_sentence.presence || "Could not save that credential."
      else
        render :index, status: :unprocessable_entity
      end
    end

    def refresh
      credential = @owner.credentials.find(params[:id])
      raise ActiveRecord::RecordNotFound unless credential.gateway?
      credential.refresh_gateway_models!
      notice = credential.gateway_models_fetched? ? "Refreshed models from your gateway." : "Couldn’t refresh models from your gateway; using the default models."
      redirect_to return_path, status: :see_other, notice: notice
    end

    def destroy
      credential = @owner.credentials.find(params[:id])
      previous_models = credential.secret.is_a?(Hash) ? credential.secret["previous_models"] : nil
      enabled_by_gateway = credential.enabled_gateway_only?
      Credential.transaction do
        credential.destroy!
        deactivate_gateway(previous_models, lift_confinement: enabled_by_gateway) if credential.gateway?
      end
      redirect_to return_path, status: :see_other, notice: removed(credential)
    end

    private
      def set_owner
        @owner = @workspace = Current.user.owned_workspaces.find(params[:workspace_id])
      end

      def replace(credential)
        Credential.transaction do
          if credential.gateway?
            prior_models = snapshot_previous_models
            enabled_by_gateway = own_gateway_enables_confinement?
          end
          @owner.credentials.where(kind: credential.kind).destroy_all if credential.kind
          if credential.gateway?
            extra = { "enabled_gateway_only" => enabled_by_gateway }
            extra["previous_models"] = prior_models if prior_models.present?
            credential.secret = credential.secret.merge(extra)
          end
          credential.save || raise(ActiveRecord::Rollback)
          activate_gateway(credential) if credential.gateway?
          true
        end
      end

      def own_gateway_enables_confinement?
        return true unless @workspace.gateway_only?
        @owner.credentials.gateway.thinking.first&.enabled_gateway_only? == true
      end

      def snapshot_previous_models
        carried = @owner.credentials.gateway.thinking.first&.secret
        prior = carried.is_a?(Hash) && carried["previous_models"].is_a?(Hash) ? carried["previous_models"].dup : {}
        @workspace.agents.find_each do |agent|
          prior[agent.id.to_s] ||= agent.model unless AiGateway.own_gateway_route?(agent.model)
        end
        prior
      end

      def activate_gateway(credential)
        verified = credential.verified_gateway_model
        route = "#{Credential::OWN_GATEWAY_PROVIDER}/#{verified}" if verified
        @workspace.update!(gateway_only: true) unless @workspace.gateway_only?
        return unless route
        @workspace.agents.where.not(model: route).find_each { it.update!(model: route) }
      end

      def deactivate_gateway(previous_models, lift_confinement:)
        if lift_confinement && @workspace.gateway_only? && !AiGateway.workspace_ids.include?(@workspace.id.to_s)
          @workspace.update!(gateway_only: false)
        end
        @workspace.agents.find_each { |agent| restore_agent_model(agent, previous_models&.dig(agent.id.to_s)) }
      end

      def restore_agent_model(agent, previous)
        if AiGateway.confined?(agent.workspace)
          target = AiGateway.counterpart(agent.model, agent.workspace)
          agent.update!(model: target) if target && target != agent.model && Agent.models_for(agent.workspace, agent).include?(target)
        elsif previous.present? && !AiGateway.own_gateway_route?(previous)
          Agent.models_for(agent.workspace, agent).include?(previous) ? agent.update!(model: previous) : agent.update_column(:model, previous)
        elsif AiGateway.own_gateway_route?(agent.model)
          target = AiGateway.counterpart(agent.model, agent.workspace)
          agent.update!(model: target) if target && target != agent.model
        end
      end

      # Valid but for the name its kind's saved row already has, which `replace` removes before it saves this one.
      def shaped?(credential)
        credential.validate
        credential.errors.delete(:name, :taken)
        credential.errors.none?
      end

      def gateway_takes?(credential)
        if credential.gateway? && @owner.is_a?(Workspace) && AiGateway.workspace_ids.include?(@workspace.id.to_s)
          credential.errors.add(:base, "This office uses the install’s AI gateway and can’t add a separate gateway.")
          return false
        end
        refusal = credential.gateway_refusal(current_model: current_model_for_gateway)
        return true unless refusal
        unchanged = " Your saved key hasn’t changed." if @owner.credentials.gateway.exists?
        credential.errors.add(:base, "#{refusal}#{unchanged}")
        false
      end

      def current_model_for_gateway = @workspace.agents.order(:id).pick(:model)

      # A gateway's address is sealed with its key; no other kind has one.
      def secret_from(fields, kind)
        { "key" => fields[:secret].to_s.strip, "base_url" => (fields[:base_url].to_s.strip if kind == "gateway") }.compact
      end

      def saved(credential) = credential.saved

      def removed(credential)
        return "Removed your #{credential.phrase}." unless credential.gateway?
        if AiGateway.confined?(@workspace.reload)
          "Removed your gateway. This office stays on gateway models only."
        else
          "Removed your gateway. Your assistants now run on Acorn’s AI again, from the next message."
        end
      end

      def return_path = returning_to_setup? ? setup_path : [ @owner, :credentials ]

      # Exact match only: never pass a parameter to redirect_to.
      def returning_to_setup? = params[:return_to] == setup_path
  end
end
