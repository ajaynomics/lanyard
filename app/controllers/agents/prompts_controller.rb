module Agents
  class PromptsController < ApplicationController
    include AgentSettings
    # Not found for a self-serve owner (SettingsHelper#agent_sections).
    before_action { raise ActiveRecord::RecordNotFound if @agent.workspace.self_serve? }
    before_action :go_to_address, only: :index

    before_action :set_prompt, only: %i[ edit update destroy ]

    def index
    end

    def new
      @prompt = @agent.prompts.new
    end

    def create
      @prompt = @agent.prompts.new(prompt_params)
      if @prompt.save
        redirect_to agent_section_path(@agent, :prompts), notice: "Saved #{@prompt}. Type it in a message to use it."
      else
        render :new, status: :unprocessable_entity
      end
    end

    def edit
    end

    def update
      if @prompt.update(prompt_params)
        redirect_to agent_section_path(@agent, :prompts), notice: "Saved #{@prompt}."
      else
        render :edit, status: :unprocessable_entity
      end
    end

    def destroy
      @prompt.destroy!
      redirect_to agent_section_path(@agent, :prompts), notice: "Removed #{@prompt}."
    end

    private
      def set_prompt
        @prompt = @agent.prompts.find(params[:id])
      end

      def prompt_params
        params.expect(prompt: %i[ name description body ])
      end
  end
end
