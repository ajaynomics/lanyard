class AgentsController < ApplicationController
  layout "settings", only: %i[ show update destroy ]
  before_action :set_agent, only: %i[ show update destroy ]
  before_action :set_from, only: %i[ new create ]
  before_action :set_workspace, only: %i[ new create ]

  # A name is all a new agent needs: it starts from the install's starter, and
  # its first messages tell it the rest. From a reply (`from`), it starts with
  # a copy of that agent's thread up to the reply instead (User#start_agent_from).
  def new
    @agent = Agent.new
  end

  def create
    attributes = params.expect(agent: %i[ name title purpose email_name workspace_id template ])
    name = attributes[:name].to_s.squish
    # The field is its own part, beside the fixed .handle@ where its address is under the handle (Agent#email_name_from).
    email_name = Agent.new(user: Current.user, workspace: @from ? @from.conversation.agent.workspace : @workspace).email_name_from(attributes[:email_name])
    agent = if @from
      Current.user.start_agent_from(@from, name: name, title: attributes[:title], purpose: attributes[:purpose], email_name: email_name,
        request_id: params[:request_id])
    else
      purpose = preset_purpose(attributes[:template], attributes[:purpose])
      Current.user.start_agent(name, title: attributes[:title], purpose: purpose, email_name: email_name,
        workspace: @workspace)
    end
    ahoy.track "Agent created", agent_id: agent.id
    refresh_or_redirect_to conversation_page_path(agent.conversation), status: :see_other
  rescue ActiveRecord::RecordInvalid => invalid
    @agent = invalid.record
    # Past the self-serve cap, the page says how to get another rather than the form saying no.
    return render :limit, status: :forbidden if @agent.errors.added?(:base, :agent_limit)
    # The form shows each field's error at the field; one about the whole agent shows here.
    if (whole = @agent.errors.full_messages_for(:base)).any?
      flash.now[:alert] = whole.to_sentence
    end
    render :new, status: :unprocessable_entity
  rescue DurableAssistants::PiDurable::Client::Error, Conversation::Mismatch => error
    raise unless @from
    Rails.error.report(RuntimeError.new("Agent fork failed (#{error.class.name})"), handled: true, context: { agent_id: @from.conversation.agent_id })
    @agent = Agent.new(name: name, title: attributes[:title], email_name: attributes[:email_name])
    flash.now[:alert] = "#{@from.conversation.agent}’s thread could not be copied just now, so no agent was made. Try again in a moment."
    render :new, status: :unprocessable_entity
  end

  # Its settings' General section, at its address under its person's username: an old link, by its id or a
  # username they left, is sent there for good.
  def show
    redirect_to agent_page_path(@agent), status: :moved_permanently unless request.path == agent_page_path(@agent)
  end

  # `/model` and `/thinking` in a conversation send `command`, and go back to
  # where they were typed, saying so; the settings save as they change, and
  # an error sits at its field.
  def update
    # On the basic plan its model is BASIC_MODEL and its thinking the starter's (Agent#running_model): either command says so.
    if params[:command] && @agent.plan_fixes?(Array(params[:agent].try(:keys)))
      return redirect_back_or_to(@agent, alert: Agent::BasicPlan.fixed(@agent.workspace), status: :see_other)
    end
    return choose_model if params[:command] == "model"

    attributes = agent_params
    if attributes.key?(:own_instruction_approval) && !Current.admin?
      raise ActiveRecord::RecordNotFound
    end
    raise ActiveRecord::RecordNotFound if attributes.key?(:ai_assistant_signature) && !@agent.owned_by?(Current.user)
    # A self-serve owner's page has no model or thinking to choose (agents/show); `/model` and `/thinking` still work.
    raise ActiveRecord::RecordNotFound if @agent.workspace.self_serve? && !params[:command] && attributes.keys.intersect?(%w[ model thinking_level claude_route ])
    if (source = locked_send_switch(attributes))
      return redirect_to (@agent.workspace.self_serve? ? agent_page_path(@agent) : agent_section_path(@agent, :permissions)), alert: "Ask before every send is set for #{source}.", status: :see_other
    end

    if save_settings(attributes)
      params[:command] ? redirect_back_or_to(@agent, notice: "Saved. #{@agent.name} uses this from the next message.", status: :see_other) : saved(@agent)
    elsif params[:command]
      redirect_back_or_to @agent, alert: @agent.errors.full_messages.to_sentence, status: :see_other
    else
      render :show, status: :unprocessable_entity
    end
  end

  # Only with its name typed: an agent, its address and its computer are not
  # undone.
  def destroy
    if params[:confirm_name].to_s.squish == @agent.name
      @agent.destroy!
      ahoy.track "Agent deleted"
      flash[:notice] = "Deleted #{@agent.name}."
      refresh_or_redirect_to root_path, status: :see_other
    else
      @confirm_error = "Type #{@agent.name} exactly to delete it."
      render :show, status: :unprocessable_entity
    end
  end

  private
    # `/model haiku` switches when one model on offer matches, and otherwise
    # says which do, or that none does, in words. What was typed is never
    # repeated: it could be a whole message, and the alert rides in the
    # session cookie.
    def choose_model
      words = params.dig(:agent, :model).to_s.strip
      matches = ModelCatalog.matching(words, workspace: @agent.workspace, agent: @agent)
      if matches.one?
        if @agent.update(model: matches.sole.id)
          redirect_back_or_to @agent, notice: "Saved. #{@agent.name} uses #{matches.sole.label} from the next message.", status: :see_other
        else
          redirect_back_or_to @agent, alert: @agent.errors.full_messages.to_sentence, status: :see_other
        end
      elsif matches.many?
        redirect_back_or_to @agent, alert: "That could be #{matches.map(&:described).to_sentence(two_words_connector: " or ", last_word_connector: ", or ")}. Type more of the one you want.", status: :see_other
      else
        offered = ModelCatalog.choices(workspace: @agent.workspace, agent: @agent).map(&:described).to_sentence(two_words_connector: " or ", last_word_connector: ", or ")
        redirect_back_or_to @agent, alert: [ (words.empty? ? "Type a model after /model." : "No model matches that name."), ("You can choose #{offered}." if offered.present?) ].compact.join(" "), status: :see_other
      end
    end

    def set_agent
      @agent = params[:handle] ? find_agent_by_address : find_in_workspace(:agents, params[:id])
    end

    # Where a new agent is made: the workspace the person chose, from its group's
    # menu, a thread of it or the form, one of theirs; otherwise the one they
    # used last. The form shows which, to change.
    def set_workspace
      id = params.dig(:agent, :workspace_id).presence || params[:workspace_id].presence
      @workspace = id ? Current.user.workspaces.find(id) : Current.workspace
    end

    def preset_purpose(key, purpose)
      return purpose if key.blank?

      template = Agent::Template.all.find { it.key == key }
      raise ActiveRecord::RecordNotFound unless template

      [ template.purpose, purpose.presence&.strip ].compact.join("\n\n").presence
    end

    # Only the person's own finished reply: one of their own agents' in this workspace, never another member's
    # The form carries a request id, so sending it twice makes one fork.
    def set_from
      return if params[:from].blank?
      @from = Current.workspace.messages.where(agents: { user_id: Current.user.id }).find(params[:from])
      raise ActionController::BadRequest unless @from.answer?
      raise ActionController::BadRequest if action_name == "create" && !Agent::Access.valid_id?(params[:request_id])
    end

    def locked_send_switch(attributes)
      Tool::AsksEverySend::SETTINGS.each do |name, (flag, _)|
        if attributes.key?(flag) && !ActiveModel::Type::Boolean.new.cast(attributes[flag])
          source = @agent.workspace.asks_every_source(name)
          return source if source
        end
      end
      nil
    end

    def save_settings(attributes)
      return @agent.update(attributes) unless attributes.key?(:asks_every_email)

      Workspace::ApprovalChange.save_agent_settings(@agent, attributes, by: Current.user, email: Current.email)
    end

    def agent_params
      params.expect(agent: [ :name, :title, :instructions, :model, :thinking_level, :claude_route, :time_zone,
        :asks_every_email, :asks_external_email, :asks_every_text, :asks_every_imessage, :asks_every_concourse_send, :own_instruction_approval, :ai_assistant_signature,
        tool_names: [], capabilities: [] ]).tap do |attributes|
        %i[ tool_names capabilities ].each { attributes[it] = Array(attributes[it]).compact_blank if attributes.key?(it) }
      end
    end
end
