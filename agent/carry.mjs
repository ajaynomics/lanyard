// A thread another install's sidecar ran, moved in with its workspace
// (docs/import.md). Rails names a copy of that install's store, put in this
// install's storage folder, and the thread's id there; the thread here starts
// with what its model saw there, as one entry, so the next answer follows on
// rather than starting over. Its system messages stay behind: this sidecar
// declares its own prompt and tools at the next run.
//
// The copy is read from a private copy of it, never opened in place: opening
// a store writes to it. One read per store per process, whatever the number
// of threads.
import { copyFile, mkdtemp, realpath, rm, stat } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { dirname, join, sep } from 'node:path';
import { Harness, createRegistry } from '@earendil-works/pi-durable';
import { openNodeSqliteStorage } from '@earendil-works/pi-durable/storage/sqlite/node';
import { ApiError } from './state.mjs';

export const CARRIED = 'app.carried';

export function carrier({ storePath, models, context, logError = line => console.error(line) }) {
  // The storage folder the sidecar's store lives in (storage/agent/durable.sqlite).
  const root = dirname(dirname(storePath));
  const opened = new Map();
  const dropFolder = async (folder, why) => {
    if (!folder) return;
    try { await rm(folder, { recursive: true, force: true }); }
    catch (error) { logError(`carry: temp folder cleanup failed (${why}): ${error?.message ?? error}`); }
  };

  async function open(store) {
    let path;
    try { path = await realpath(store); } catch { throw new ApiError(422, 'invalid_carry'); }
    const within = await realpath(root);
    if (!path.startsWith(within + sep) || !(await stat(path)).isFile()) throw new ApiError(422, 'invalid_carry');
    if (!opened.has(path)) {
      let pending;
      pending = (async () => {
        const folder = await mkdtemp(join(tmpdir(), 'carry-'));
        try {
          await copyFile(path, join(folder, 'store.sqlite'));
          const harness = await Harness.open(await openNodeSqliteStorage(join(folder, 'store.sqlite')), { models, registry: createRegistry() },
            context, { readOnly: true });
          return { harness, folder };
        } catch (error) {
          if (opened.get(path) === pending) opened.delete(path);
          await dropFolder(folder, 'open failed');
          throw error;
        }
      })();
      opened.set(path, pending);
    }
    return (await opened.get(path)).harness;
  }

  return {
    valid(carry) {
      if (carry === undefined) return undefined;
      if (!carry || typeof carry !== 'object' || typeof carry.store !== 'string' || !Number.isSafeInteger(carry.conversationId))
        throw new ApiError(422, 'invalid_carry');
      return { store: carry.store, conversationId: carry.conversationId };
    },
    // The model messages of the thread there, as its next request would send them.
    async messages(carry) {
      const harness = await open(carry.store);
      let view;
      try { view = await (await harness.conversation(carry.conversationId, context)).context(context); } catch { throw new ApiError(422, 'invalid_carry'); }
      if (view.entries.length === 0) throw new ApiError(422, 'invalid_carry');
      return view.messages.filter(message => message.role !== 'system');
    },
    async close() {
      const pendingStores = [...opened.entries()];
      opened.clear();
      for (const [path, pending] of pendingStores) {
        let openedStore;
        try {
          openedStore = await pending;
        } catch (error) {
          logError(`carry close: store open failed (${path}): ${error?.message ?? error}`);
          continue;
        }
        try {
          await openedStore.harness?.close(context);
        } catch (error) {
          logError(`carry close: harness close failed (${path}): ${error?.message ?? error}`);
        }
        await dropFolder(openedStore.folder, path);
      }
    }
  };
}
