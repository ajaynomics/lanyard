class ToolEnableJob < ApplicationJob
  discard_on ActiveJob::DeserializationError

  def perform(invocation)
    Approval::ToolEnable.new(invocation).apply! if invocation.tool_enable?
  end
end
