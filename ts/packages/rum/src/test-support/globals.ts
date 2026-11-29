/** Sets properties of globalThis until the returned function restores them. Tests only; never built. */
export function withGlobals(values: Record<string, unknown>): () => void {
  const saved = Object.keys(values).map((k) => [k, Object.getOwnPropertyDescriptor(globalThis, k)] as const);
  for (const [k, v] of Object.entries(values)) {
    Object.defineProperty(globalThis, k, { value: v, configurable: true, writable: true });
  }
  return () => {
    for (const [k, d] of saved) {
      if (d === undefined) Reflect.deleteProperty(globalThis, k);
      else Object.defineProperty(globalThis, k, d);
    }
  };
}
