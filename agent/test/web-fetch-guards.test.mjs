// web-fetch.mjs's guards that no test held, each through the function the
// tool calls (fetchPublicHttp, fetchGeminiUrlContext) or the tool itself,
// with a stand-in fetch and DNS: nothing here leaves the process.
import assert from 'node:assert/strict';
import test from 'node:test';
import { GOOGLE_AI_ULTRA_PROVIDER } from '../google-ai-ultra-subscription.mjs';
import { fetchGeminiUrlContext, fetchPublicHttp, webFetchExtension } from '../web-fetch.mjs';

const PUBLIC_DNS = async () => [{ address: '93.184.216.34', family: 4 }];
const URL_ = 'https://docs.example.com/guide';
const page = (body, headers = { 'content-type': 'text/plain' }, status = 200) => new Response(body, { status, headers });

test('an IP address the address check passes but the platform calls reserved is never fetched', async () => {
  const asked = [];
  await assert.rejects(fetchPublicHttp({ url: 'http://198.18.0.1/', fetch: async url => { asked.push(url); return page('x'); }, lookup: PUBLIC_DNS }),
    { message: 'Private and local addresses are not fetched.' });
  assert.deepEqual(asked, []);
});

test('a redirect with no destination, and an answer that is not OK, are refused in words', async () => {
  const fetchOnce = response => fetchPublicHttp({ url: URL_, fetch: async () => response, lookup: PUBLIC_DNS });
  await assert.rejects(fetchOnce(page(null, {}, 302)), { message: 'The page redirected without a destination.' });
  await assert.rejects(fetchOnce(page('Not here', {}, 404)), { message: `Could not fetch ${URL_} (the site answered HTTP 404).` });
});

test('with no media type a page is read as text, an empty body is empty, and one with NUL bytes is refused as binary', async () => {
  const fetchOnce = response => fetchPublicHttp({ url: URL_, fetch: async () => response, lookup: PUBLIC_DNS });
  assert.equal((await fetchOnce(page('Plain words.', {}))).text, `Fetched ${URL_}\n\nPlain words.`);
  assert.equal((await fetchOnce(page(null))).text, `Fetched ${URL_}\n\n(empty response)`);
  await assert.rejects(fetchOnce(page(Buffer.from([0x50, 0x4b, 0x00, 0x03]), {})), /returned binary content/);
});

// Gemini's url_context answering as these server-sent events.
const stream = (events, end = 'data: [DONE]\n\n') => async () => new Response(
  events.map(event => `data: ${JSON.stringify(event)}\n\n`).join('') + end, { status: 200, headers: { 'content-type': 'text/event-stream' } });
const result = (status = 'success') => [{ url: URL_, status }];
const textDelta = { event_type: 'step.delta', delta: { type: 'text', text: 'The guide says hello.' } };
const completed = (extra = {}) => ({ event_type: 'interaction.completed', interaction: { status: 'completed', ...extra } });
const gemini = fetch => fetchGeminiUrlContext({ url: URL_, token: 'synthetic-token', fetch });

test("url_context reads its page's results from a step's start, a delta or the interaction's outputs", async () => {
  for (const [where, events] of [
    ['start', [{ event_type: 'step.start', step: { type: 'url_context_result', result: result() } },
      { event_type: 'step.start', step: { type: 'model_output', content: [{ type: 'text', text: 'The guide says hello.' }] } }, completed()]],
    ['delta', [{ event_type: 'step.delta', delta: { type: 'url_context_result', result: result() } }, textDelta, completed()]],
    ['outputs', [textDelta, completed({ outputs: [{ type: 'url_context_result', result: result() }] })]]]) {
    const found = await gemini(stream(events));
    assert.equal(found.ok, true, where);
    assert.equal(found.text, 'The guide says hello.', where);
  }  // The last event may end the stream with no blank line after it.
  const last = [{ event_type: 'step.start', step: { type: 'url_context_result', result: result() } }, textDelta];
  const unended = async () => new Response(last.map(event => `data: ${JSON.stringify(event)}\n\n`).join('') + `data: ${JSON.stringify(completed())}`,
    { status: 200 });
  assert.equal((await gemini(unended)).ok, true, 'unended');
});

test('url_context fails over to a direct read on an error result, an error event, a failed interaction, no body or no end', async () => {
  const success = { event_type: 'step.start', step: { type: 'url_context_result', result: result() } };
  for (const [why, fetch] of [
    ['is_error', stream([{ event_type: 'step.start', step: { type: 'url_context_result', is_error: true, result: result() } }, textDelta, completed()])],
    ['error event', stream([success, textDelta, { event_type: 'error', error: { message: 'made up' } }, completed()])],
    ['failed', stream([success, textDelta, completed({ status: 'failed' })])],
    ['no body', async () => new Response(null, { status: 200 })],
    ['no end', stream([success, textDelta], ': keep-alive')]]) {
    assert.equal((await gemini(fetch)).ok, false, why);
  }
});

// The tool on Google AI Ultra, its url_context answered by `gemini`, its direct read by `direct`.
function ultraTool({ gemini: answer, direct = async () => page('Read directly.') }) {
  const tool = webFetchExtension({ credential: async () => ({ key: 'synthetic-token' }), reserve: async () => ({}), lookup: PUBLIC_DNS,
    fetch: (url, init) => String(url).includes('interactions:') ? answer(url, init) : direct(url, init) }).tools[0];
  const api = { conversationId: 1, agent: async () => ({ model: { provider: GOOGLE_AI_ULTRA_PROVIDER, modelId: 'gemini-3.5-pro' } }) };
  return (args, ctx = {}) => tool.execute(args, api, ctx);
}

test("url_context's sources leave out anything not http(s) and any repeat", async () => {
  const run = ultraTool({ gemini: stream([{ event_type: 'step.start', step: { type: 'url_context_result', result: result() } }, textDelta,
    { event_type: 'step.delta', delta: { type: 'text_annotation_delta', annotations: [
      { type: 'url_citation', url: URL_, title: 'Guide' }, { type: 'url_citation', url: URL_, title: 'Again' },
      { type: 'url_citation', url: 'javascript:alert(1)', title: 'Script' }] } }, completed()]) });
  const text = (await run({ url: URL_ })).output[0].text;
  assert.match(text, /Sources:\n- \[Guide\]\(https:\/\/docs\.example\.com\/guide\)$/);
});

test("a direct read after url_context failed still counts url_context's tokens", async () => {
  const run = ultraTool({ gemini: stream([{ event_type: 'step.start', step: { type: 'url_context_result', result: result('error') } }, textDelta,
    completed({ usage: { total_input_tokens: 200, total_output_tokens: 10, total_tokens: 210 } })]) });
  const fetched = await run({ url: URL_ });
  assert.equal(fetched.output[0].text, `Fetched ${URL_}\n\nRead directly.`);
  assert.equal(fetched.usage?.totalTokens, 210);
});

test('a cancel during url_context or the direct read stops the call; it never reads on or answers as a failure', async () => {
  const cancelling = controller => async () => { controller.abort(); throw new DOMException('made-up abort', 'AbortError'); };
  const duringGemini = new AbortController();
  let readDirectly = false;
  await assert.rejects(ultraTool({ gemini: cancelling(duringGemini), direct: async () => { readDirectly = true; return page('x'); } })(
    { url: URL_ }, { abortSignal: duringGemini.signal }), { name: 'AbortError' });
  assert.equal(readDirectly, false);

  const duringRead = new AbortController();
  const tool = webFetchExtension({ lookup: PUBLIC_DNS, fetch: cancelling(duringRead) }).tools[0];
  await assert.rejects(tool.execute({ url: URL_ }, { agent: async () => ({ model: { provider: 'anthropic', modelId: 'claude-sonnet-5-5' } }) },
    { abortSignal: duringRead.signal }), { name: 'AbortError' });
});
