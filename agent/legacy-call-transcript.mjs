import { phoneInput } from './phone-scope.mjs';

// Only the private phone submission route supplies phone:true. Rails issues
// voice-call:<row id> for the post-call handoff and appends :held on each
// re-hold, preserving the phone marker. Live relays use call:<session>:<tool>.
export function legacyCallTranscript(entry) {
  return phoneInput(entry) && typeof entry.data.requestId === 'string' &&
    /^voice-call:[1-9][0-9]*(?::held)*$/u.test(entry.data.requestId);
}
