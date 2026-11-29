/**
 * Segment numbers shared by every tab of a session. o11y.rum.replay.segment is
 * the index of a segment in its session, and tabs share a session, so the next index per session
 * lives in localStorage under SEQUENCE_KEY as { "sessions": [["<id>", <n>], ...] } (bounded to
 * MAX_TRACKED_SESSIONS most recent sessions, while still reading the legacy
 * { "session": "<id>", "next": <n> } shape) and is read and written inside a Web Lock
 * (navigator.locks) of the same name, so two tabs never take the same index. A session not tracked
 * yet, or an unreadable payload, starts at 0.
 *
 * Where storage throws (blocked site data), the counter falls back to this tab's memory, so the tab
 * still numbers its own segments without reusing one.
 */

export const SEQUENCE_KEY = "libo11y.rum.replay.seq";
export const SEQUENCE_LOCK = "libo11y.rum.replay.seq";
export const MAX_TRACKED_SESSIONS = 16;

/** The part of navigator.locks the counter uses. */
export interface LockManagerLike {
  request<T>(name: string, cb: () => Promise<T> | T): Promise<T>;
}

/** Per-storage high-water counters per session, so mid-session storage failures and recoveries never reuse an index. */
const memory = new WeakMap<object, Map<string, number>>();

function validNext(n: unknown): n is number {
  return typeof n === "number" && Number.isSafeInteger(n) && n >= 0;
}

function prune(map: Map<string, number>): void {
  while (map.size > MAX_TRACKED_SESSIONS) {
    const oldest = map.keys().next().value;
    if (oldest === undefined) break;
    map.delete(oldest);
  }
}

function setBounded(map: Map<string, number>, sessionId: string, next: number): void {
  map.delete(sessionId);
  map.set(sessionId, next);
  prune(map);
}

function memoryMap(storage: object): Map<string, number> {
  let map = memory.get(storage);
  if (map === undefined) {
    map = new Map();
    memory.set(storage, map);
  }
  return map;
}

function readAll(raw: string | null): Map<string, number> {
  const map = new Map<string, number>();
  try {
    const v = JSON.parse(raw ?? "null") as {
      sessions?: unknown;
      session?: unknown;
      next?: unknown;
    } | null;
    if (typeof v !== "object" || v === null || Array.isArray(v)) return map;
    if (Array.isArray(v.sessions)) {
      for (const entry of v.sessions) {
        if (
          Array.isArray(entry) &&
          entry.length >= 2 &&
          typeof entry[0] === "string" &&
          entry[0] !== "" &&
          validNext(entry[1])
        ) {
          const prev = map.get(entry[0]) ?? 0;
          map.delete(entry[0]);
          map.set(entry[0], Math.max(prev, entry[1]));
        }
      }
    } else if (typeof v.session === "string" && v.session !== "" && validNext(v.next)) {
      map.set(v.session, v.next);
    }
  } catch {
    // unreadable: start again
  }
  prune(map);
  return map;
}

/**
 * Takes the next segment index of sessionId under the lock. proceed is checked once the lock is
 * granted, which can be long after the call: when it is false (consent was revoked meanwhile) the
 * counter is neither read nor written and the promise rejects. Otherwise it rejects only when the
 * lock does.
 */
export function allocateSegment(
  sessionId: string,
  storage: Pick<Storage, "getItem" | "setItem">,
  locks: LockManagerLike,
  proceed: () => boolean = () => true,
): Promise<number> {
  return locks.request(SEQUENCE_LOCK, () => {
    if (!proceed()) throw new Error("rum-replay: segment numbering is no longer allowed");
    const kept = memoryMap(storage);
    const floor = kept.get(sessionId) ?? 0;
    let storedIfRead = 0;
    let next: number;
    try {
      const map = readAll(storage.getItem(SEQUENCE_KEY));
      for (const [id, val] of map) {
        const k = kept.get(id);
        if (k !== undefined && k > val) map.set(id, k);
      }
      const stored = map.get(sessionId) ?? 0;
      storedIfRead = stored;
      next = Math.max(stored, floor);
      setBounded(map, sessionId, next + 1);
      storage.setItem(SEQUENCE_KEY, JSON.stringify({ sessions: [...map] }));
      setBounded(kept, sessionId, next + 1);
    } catch {
      next = Math.max(storedIfRead, floor);
      setBounded(kept, sessionId, next + 1);
    }
    return next;
  });
}

/** Removes the counter (consent revoked). Never throws. */
export function clearSequence(storage: Pick<Storage, "removeItem">): void {
  memory.delete(storage);
  try {
    storage.removeItem(SEQUENCE_KEY);
  } catch {
    // nothing stored to remove
  }
}
