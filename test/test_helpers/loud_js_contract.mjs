import assert from 'node:assert/strict';
import { register } from 'node:module';
import test from 'node:test';
import { pathToFileURL } from 'node:url';

const root = pathToFileURL(`${process.cwd()}/`).href;
globalThis.__registeredControllers = {};

const hookSource = `
export async function resolve(specifier, context, nextResolve) {
  if (specifier === '@hotwired/stimulus') return { url: 'mock:stimulus', shortCircuit: true };
  if (specifier === '@hotwired/turbo-rails') return { url: 'mock:turbo', shortCircuit: true };
  if (specifier === '@hotwired/hotwire-native-bridge') return { url: 'mock:bridge', shortCircuit: true };
  if (specifier === '@novnc/novnc') return { url: 'mock:novnc', shortCircuit: true };
  if (specifier === 'controllers/application') return { url: 'mock:controllers-application', shortCircuit: true };
  if (specifier === 'controllers/attachments_controller') return { url: 'mock:attachments', shortCircuit: true };
  if (specifier === 'controllers/composer_controller') return { url: 'mock:composer', shortCircuit: true };
  return nextResolve(specifier, context);
}

export async function load(url, context, nextLoad) {
  if (url === 'mock:stimulus') {
    return { format: 'module', shortCircuit: true, source: 'export class Controller {}' };
  }
  if (url === 'mock:controllers-application') {
    return {
      format: 'module',
      shortCircuit: true,
      source: 'export const application = { register: (id, klass) => { globalThis.__registeredControllers[id] = klass; } };'
    };
  }
  if (url === 'mock:turbo') {
    return {
      format: 'module',
      shortCircuit: true,
      source: 'export const Turbo = { config: { forms: {} }, FetchResponse: class {} }; export const cable = { getConsumer: () => Promise.reject(new Error("consumer failed")) };'
    };
  }
  if (url === 'mock:attachments') return { format: 'module', shortCircuit: true, source: 'export const fileChip = () => ({});' };
  if (url === 'mock:composer') return { format: 'module', shortCircuit: true, source: 'export const fill = (b, t) => { b.value = t; }; export const say = (f, ...p) => f.querySelector("#composer_error")?.replaceChildren(...p.filter(Boolean));' };
  if (url === 'mock:bridge') {
    return {
      format: 'module',
      shortCircuit: true,
      source: 'export class BridgeComponent { static get shouldLoad() { return true } connect() {} disconnect() {} send() {} removePendingCallbacks() {} removePendingMessages() {} }'
    };
  }
  if (url === 'mock:novnc') {
    return {
      format: 'module',
      shortCircuit: true,
      source: 'throw new Error("novnc import failed");'
    };
  }
  return nextLoad(url, context);
}
`;

register(`data:text/javascript;base64,${Buffer.from(hookSource).toString('base64')}`);

const flushMicrotasks = () => new Promise(resolve => setImmediate(resolve));

function withUnhandledAndConsoleSpy(fn) {
  const originalError = console.error;
  const errors = [];
  const unhandled = [];
  const onUnhandled = reason => unhandled.push(reason);
  console.error = (...args) => errors.push(args);
  process.on('unhandledRejection', onUnhandled);
  return Promise.resolve()
    .then(() => fn({ errors, unhandled }))
    .finally(() => {
      console.error = originalError;
      process.off('unhandledRejection', onUnhandled);
    });
}

test('screen controller catches @novnc/novnc import failure and shows status message', async () => {
  const { default: ScreenController } = await import(new URL('app/javascript/screen/screen_controller.js', root).href);
  const controller = new ScreenController();
  controller.element = { isConnected: true };
  controller.statusTarget = { textContent: '', hidden: true };

  await controller.connect();

  assert.equal(controller.statusTarget.hidden, false);
  assert.equal(controller.statusTarget.textContent, "Couldn't open the screen. Reload to try again.");
});

test('push device controller leaves visible status when initial permission read times out', async t => {
  const { default: PushDeviceController } = await import(new URL('app/javascript/native/push_device_controller.js', root).href);
  t.mock.timers.enable({ apis: ['setTimeout'] });
  try {
    const controller = new PushDeviceController();
    controller.hasDeniedTarget = true;
    controller.resultTarget = { textContent: '', hidden: true };

    controller.connect();
    t.mock.timers.tick(2000);

    assert.equal(controller.resultTarget.hidden, false);
    assert.equal(controller.resultTarget.textContent, "Couldn't check notification permission on this iPhone. Try again.");
  } finally {
    t.mock.timers.reset();
  }
});

test('cable handshake logs and catches consumer rejection instead of leaking unhandledRejection', async () => {
  await withUnhandledAndConsoleSpy(async ({ errors, unhandled }) => {
    await import(new URL('app/javascript/cable_handshake.js', root).href);
    await flushMicrotasks();

    assert.equal(unhandled.length, 0);
    assert.equal(errors.filter(args => String(args[0]).includes('Cable handshake watcher failed:')).length, 1);
  });
});

test('unsaved guard logs and catches confirm rejection while keeping edits unsaved', async () => {
  await withUnhandledAndConsoleSpy(async ({ errors, unhandled }) => {
    const previousTurbo = globalThis.Turbo;
    globalThis.Turbo = { config: { forms: { confirm: () => Promise.reject(new Error('confirm failed')) } } };
    try {
      await import(new URL('app/javascript/unsaved.js', root).href);
      const UnsavedController = globalThis.__registeredControllers.unsaved;
      const controller = new UnsavedController();
      controller.dirty = true;
      controller.messageValue = 'Leave?';
      controller.element = {};

      let prevented = false;
      let proceeded = false;
      controller.guard({ preventDefault: () => { prevented = true; } }, () => { proceeded = true; });
      await flushMicrotasks();

      assert.equal(prevented, true);
      assert.equal(proceeded, false);
      assert.equal(controller.dirty, true);
      assert.equal(unhandled.length, 0);
      assert.equal(errors.filter(args => String(args[0]).includes('Unsaved confirmation failed:')).length, 1);
    } finally {
      globalThis.Turbo = previousTurbo;
    }
  });
});

test('echo controller refills draft after 10s bound and keeps committed sends clean', async t => {
  const { default: Echo } = await import(new URL('app/javascript/controllers/echo_controller.js', root).href);
  Object.defineProperty(globalThis, 'navigator', { value: { onLine: true }, configurable: true });
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const run = id => {
    const obs = [], kids = [], ev = {}, err = { textContent: '', replaceChildren(...p) { this.textContent = p.join(''); } };
    globalThis.MutationObserver = class { constructor(cb) { this.cb = cb; obs.push(this); } observe() { this.on = true; } disconnect() { this.on = false; } };
    const node = (pending, text = '', dataset = {}) => {
      const b = { textContent: text, remove() {} }, html = [];
      return { pending, dataset, isConnected: false, html, querySelectorAll: () => [], querySelector: s => (s.includes('bubble') ? b : null), insertAdjacentHTML: (_p, h) => html.push(h), remove() { this.isConnected = false; kids.splice(kids.indexOf(this), 1); } };
    };
    const m = { dataset: { conversationId: '12' }, querySelector: () => null, append(n) { n.isConnected = true; kids.push(n); obs.forEach(o => o.on && o.cb()); }, querySelectorAll: s => kids.filter(n => (s.includes(':not') ? !n.pending : n.pending)) };
    const field = { tagName: 'TEXTAREA', value: '', isConnected: true }, req = { value: id };
    const form = req.form = { id: 'composer', isConnected: true, dataset: { authorId: '7' }, matches: s => s === '[data-echo]', querySelector: s => (s.includes('content') ? field : err), addEventListener: (k, f) => (ev[k] = f), removeEventListener() {} };
    const c = Object.assign(new Echo(), { hasWorkingTarget: false, messageTarget: { content: { firstElementChild: { cloneNode: () => node(true) } } }, element: { querySelector: s => (s === '#messages' ? m : s.includes('request_id') ? req : null), querySelectorAll: () => [] } });
    c.connect();
    return { kids, field, err, req, send(text) { field.value = text; const b = new FormData(); b.set('request_id', req.value); b.set('content', text); c.show({ target: form, detail: { formSubmission: { body: b } } }); ev['turbo:submit-end']({ detail: { success: false } }); }, commit(text) { m.append(node(false, text, { role: 'user', requestId: id, authorId: '7' })); } };
  };
  try {
    const lost = run('r1'); lost.send('Hold');
    assert.match(lost.kids[0].html[0], /Not confirmed yet/);
    t.mock.timers.tick(9999); assert.equal(lost.kids.length, 1);
    t.mock.timers.tick(1);
    assert.deepEqual([ lost.kids.length, lost.field.value, lost.req.value, lost.err.textContent ], [ 0, 'Hold', 'r1', 'Not sent: no connection. Try again.' ]);

    const ok = run('r2'); ok.send('Hi'); ok.commit('Hi');
    assert.equal(ok.kids.filter(n => n.pending).length, 0); assert.notEqual(ok.req.value, 'r2');
    t.mock.timers.tick(10_000);
    assert.deepEqual([ ok.field.value, ok.err.textContent ], [ '', '' ]);
  } finally { t.mock.timers.reset(); }
});

test('echo and drafts keep pending sends across reload, clear on commit or sign-out, and log corrupt storage', async t => {
  const { default: Echo } = await import(new URL('app/javascript/controllers/echo_controller.js', root).href);
  const { default: Drafts } = await import(new URL('app/javascript/controllers/drafts_controller.js', root).href);
  const prevStorage = globalThis.localStorage;
  const storeOf = () => Object.create({
    getItem(k) { return Object.hasOwn(this, k) ? this[k] : null; },
    setItem(k, v) { this[k] = String(v); },
    removeItem(k) { delete this[k]; }
  });
  Object.defineProperty(globalThis, 'navigator', { value: { onLine: true }, configurable: true });
  t.mock.timers.enable({ apis: ['setTimeout'] });

  const mount = (id, store = storeOf(), committed = []) => {
    globalThis.localStorage = store;
    const obs = [], kids = [], ev = {};
    globalThis.MutationObserver = class { constructor(cb) { this.cb = cb; obs.push(this); } observe() { this.on = true; } disconnect() { this.on = false; } };
    const mk = (pending, text = '', dataset = {}) => ({
      pending, dataset, isConnected: !pending, querySelectorAll: () => [],
      querySelector: s => (s.includes('bubble') ? { textContent: text, remove() {} } : null),
      insertAdjacentHTML() {}, remove() { this.isConnected = false; kids.splice(kids.indexOf(this), 1); }
    });
    for (const [ cid, text, author = '7' ] of committed) kids.push(mk(false, text, { role: 'user', requestId: cid, authorId: author }));
    const m = {
      dataset: { conversationId: '12' }, querySelector: () => null,
      append(n) { n.isConnected = true; kids.push(n); obs.forEach(o => o.on && o.cb()); },
      querySelectorAll: s => kids.filter(n => (s.includes(':not') ? !n.pending : n.pending))
    };
    const err = { textContent: '', replaceChildren(...p) { this.textContent = p.join(''); } };
    const field = { tagName: 'TEXTAREA', value: '', isConnected: true }, req = { value: id };
    const form = req.form = {
      id: 'composer', isConnected: true, dataset: { authorId: '7', composerDraftKeyValue: 'draft:12' },
      matches: s => s === '[data-echo]',
      querySelector: s => (s.includes('content') ? field : s.includes('request_id') ? req : err),
      addEventListener: (k, f) => (ev[k] = f), removeEventListener() {}
    };
    const c = Object.assign(new Echo(), {
      hasWorkingTarget: false,
      messageTarget: { content: { firstElementChild: { cloneNode: () => mk(true) } } },
      element: { querySelector: s => (s === '#messages' ? m : s === '#composer' ? form : s.includes('request_id') ? req : null), querySelectorAll: () => [] }
    });
    c.connect();
    return {
      store, c, field, err, req,
      send(text, detail) {
        field.value = text;
        const b = new FormData(); b.set('request_id', req.value); b.set('content', text);
        c.show({ target: form, detail: { formSubmission: { body: b } } });
        if (detail) ev['turbo:submit-end']({ detail });
      },
      commit: (cid, text, author = '7') => m.append(mk(false, text, { role: 'user', requestId: cid, authorId: author }))
    };
  };

  try {
    const kP = 'draft:pending:12', kD = 'draft:12', ns = 'Not sent. Try again.', eq = assert.deepEqual;
    const p1 = mount('r1'), s1 = p1.store;
    p1.send('Mid flight'); assert.ok(s1.getItem(kP), 'pending draft stored on submit-start'); p1.c.disconnect();
    const r1 = mount('r2', s1);
    eq([ r1.field.value, r1.req.value, r1.err.textContent, s1.getItem(kP), s1.getItem(kD) ], [ 'Mid flight', 'r1', ns, null, 'Mid flight' ]);

    s1.setItem(kP, JSON.stringify([{ text: 'Pending', request_id: 'rq' }])); s1.setItem('other:key', 'keep');
    new Drafts().clear();
    eq([ s1.getItem(kD), s1.getItem(kP), s1.getItem('other:key') ], [ null, null, 'keep' ]);

    const s2 = storeOf(); s2.setItem(kP, JSON.stringify([{ text: 'Lost', request_id: 'r-old' }])); s2.setItem(kD, 'Typed');
    const p2 = mount('r-new', s2);
    eq([ p2.field.value, p2.req.value, p2.err.textContent ], [ 'Lost\n\nTyped', 'r-new', ns ]);

    const p3 = mount('r3'), s3 = p3.store; p3.send('Done'); p3.c.disconnect();
    const r3 = mount('r4', s3, [[ 'r3', 'Done', '7' ]]);
    eq([ r3.field.value, r3.err.textContent, s3.getItem(kP) ], [ '', '', null ]);

    const s3b = storeOf(); s3b.setItem(kP, JSON.stringify([{ text: 'Mine', request_id: 'r3b' }]));
    const r3b = mount('r4b', s3b, [[ 'r3b', 'Theirs', '99' ]]);
    eq([ r3b.field.value, r3b.req.value, r3b.err.textContent ], [ 'Mine', 'r3b', ns ]);

    const s3c = storeOf(); s3c.setItem(kP, JSON.stringify([ null, { text: '', request_id: 'rx' }, { text: 'No id' }, { text: 'Kept', request_id: 'rk' } ]));
    const r3c = mount('r4c', s3c); eq([ r3c.field.value, r3c.req.value ], [ 'Kept', 'rk' ]);

    const s3d = storeOf(); s3d.setItem(kP, JSON.stringify([{ text: 'Away', request_id: 'ra' }])); globalThis.localStorage = s3d;
    Object.assign(new Echo(), { element: { querySelector: s => (s === '#messages' ? { dataset: { conversationId: '12' } } : null) } }).connect();
    assert.ok(s3d.getItem(kP), 'no composer on the page leaves pending sends alone');

    const p4 = mount('r5'); p4.send('Confirmed', { success: true }); assert.equal(p4.store.getItem(kP), null);
    const p5 = mount('r6'); p5.send('Late', { success: false }); assert.ok(p5.store.getItem(kP)); p5.commit('r6', 'Late'); assert.equal(p5.store.getItem(kP), null);
    const p6 = mount('r7'); p6.send('Timed out', { success: false }); t.mock.timers.tick(10_000); eq([ p6.field.value, p6.store.getItem(kP) ], [ 'Timed out', null ]);

    await withUnhandledAndConsoleSpy(async ({ errors }) => {
      const sBad = storeOf(); sBad.setItem(kP, '{bad');
      const pBad = mount('r8', sBad);
      eq([ pBad.field.value, sBad.getItem(kP) ], [ '', null ]);
      assert.ok(errors.some(args => String(args[0]).includes('Could not read pending draft:')));
    });
  } finally { t.mock.timers.reset(); globalThis.localStorage = prevStorage; }
});
