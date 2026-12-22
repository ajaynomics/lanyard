// Counts the times a conversation is configured (configureAs).
export function countConfigures(runtime) {
  const counter = { count: 0 };
  const open = runtime.harness.conversation.bind(runtime.harness);
  runtime.harness.conversation = async (...args) => {
    const conversation = await open(...args);
    const configure = conversation?.configure.bind(conversation);
    if (conversation) conversation.configure = async (...rest) => { counter.count++; return configure(...rest); };
    return conversation;
  };
  return counter;
}
