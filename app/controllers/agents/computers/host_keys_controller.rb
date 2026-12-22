module Agents
  module Computers
    # An SSH computer's machine (docs/computers.md): the agent's public key,
    # for the machine's authorized_keys, and the machine's host key, which the
    # person trusts once, comparing its fingerprint with one they got another
    # way. A key that changed is never trusted from here.
    class HostKeysController < ApplicationController
      include AgentSettings
      before_action :set_computer

      # Asked of the sidecar while the page waits in a frame: reaching a
      # machine may take seconds.
      def show
        client = DurableAssistants::PiDurable::Client.new
        @public_key = client.ssh_key(keyring: @computer.ssh_keyring)["publicKey"]
        @host_key = client.ssh_host(**@endpoint)
        @key_confirmation = key_signer.generate(key_preview(@host_key.fetch("fingerprints"))) unless @host_key["trusted"]
      rescue DurableAssistants::PiDurable::Client::Error => error
        Rails.error.report(RuntimeError.new("SSH host key fetch failed (#{error.class.name})"), handled: true, context: { agent_id: @agent.id, status: error.status })
        @unreachable = true
      end

      def create
        fingerprints = Array(params[:fingerprints])
        unless fingerprints.all?(String) && key_signer.verified(params[:key_confirmation].to_s) == key_preview(fingerprints)
          return redirect_to agent_section_path(@agent, :computer), alert: "Check the host key for the current machine and SSH port. Nothing was trusted.", status: :see_other
        end

        DurableAssistants::PiDurable::Client.new.trust_ssh_host(**@endpoint, fingerprints: fingerprints)
        redirect_to agent_section_path(@agent, :computer), notice: "Trusted #{@computer.ssh_endpoint_name}.", status: :see_other
      rescue DurableAssistants::PiDurable::Client::Error => error
        Rails.error.report(RuntimeError.new("SSH host key trust failed (#{error.class.name})"), handled: true, context: { agent_id: @agent.id, status: error.status })
        redirect_to agent_section_path(@agent, :computer), status: :see_other, alert: error.status == 409 ?
          "#{@computer.ssh_endpoint_name}’s key is not the one you saw. Nothing was trusted; check it with whoever runs the machine." :
          "#{@computer.ssh_endpoint_name} could not be reached. Nothing was trusted."
      end

      private
        def set_computer
          raise ActiveRecord::RecordNotFound if @agent.workspace.self_serve?

          @computer = @agent.computer
          raise ActiveRecord::RecordNotFound unless @computer&.ssh? && @computer.valid?

          @endpoint = @computer.ssh_endpoint
        end

        # The same key can be served on different ports; the form may outlive a settings edit.
        def key_preview(fingerprints) = Agent::Canonical.digest([ @computer.id, @endpoint, fingerprints ])
        def key_signer = Rails.application.message_verifier(:ssh_host_key)
    end
  end
end
