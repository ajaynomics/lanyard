module Agents
  # What the person answered "Always" to (Permission), listed in the agent's
  # settings, where they take one back and the agent asks before the next
  # such call. Only a person's answer in the thread makes one
  # (Invocation#approve!).
  class PermissionsController < ApplicationController
    include AgentSettings
    before_action :go_to_address, only: :index

    # A self-serve owner's is a plain list of her Always answers, each to
    # undo; nothing is granted from it. It is not in her sidebar
    # (SettingsHelper#agent_sections); her assistant's page links to it.
    def index
      render :self_serve if @agent.workspace.self_serve?
    end

    def destroy
      permission = @agent.permissions.find(params[:id])
      permission.destroy!
      # Back to where it was removed: the list, or the setting it was shown beside.
      redirect_back_or_to agent_section_path(@agent, :permissions), notice: @agent.workspace.self_serve? ? done(permission) : "Removed. #{@agent} will ask first."
    end

    private
      ANYONE = { "send_email" => [ "Email anyone", "emailing" ], "send_text" => [ "Text anyone", "texting" ] }.freeze

      # In the approved words. Someone in her office she may still write to unasked (in_office), and an Always for anyone of
      # the kind still covers the person removed (Agent#allows_always?).
      def done(permission)
        if (member = in_office(permission))
          return in_office_words(member)
        end
        # A member's workspace number that is not a confirmed cell: a reply to their last text from it still goes
        # unasked (Conversation#member_reply?), and the copy has no words for it yet.
        return if permission.tool_name == "send_text" && @agent.workspace.member_contact?(permission.recipient)
        rule, verb = ANYONE[permission.tool_name]
        if rule && !permission.every_call? && @agent.permissions.exists?(tool_name: permission.tool_name, recipient: "")
          "Done. “#{rule}” is still on, so #{@agent} still won’t ask before #{verb} #{Workspace::Contact.label(permission.recipient)}."
        else
          "Done. #{@agent} will ask you first next time."
        end
      end

      def in_office_words(member)
        if member == @agent.workspace.owner
          "Done. #{@agent} still won’t ask before texting your confirmed cell, or before answering an email you sent her when the answer goes only to you."
        else
          "Done. #{@agent} still won’t ask before texting #{member.name.presence || member.email}’s confirmed cell, " \
            "or before answering an email they sent her when the answer goes only to them."
        end
      end

      # The member whose confirmed cell she texts unasked (Tool::SendText#asks), or whose address a reply to them
      # alone, answering their email, goes to unasked (Conversation#member_reply?).
      def in_office(permission)
        case permission.tool_name
        when "send_text"
          ApprovalPhone.person_in(@agent.workspace, permission.recipient)
        when "send_email"
          @agent.workspace.memberships.includes(:user).find { it.contacts.include?(permission.recipient) }&.user
        end
      end
  end
end
