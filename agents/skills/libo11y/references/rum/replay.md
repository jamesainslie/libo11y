# Session Replay (`@libo11y/rum-replay`)

Privacy-first DOM session replay for `@libo11y/rum`. First ships in `ts/v0.4.0` alongside gateway replay storage in `go/o11yrum/v0.2.0` (install from the `ts/v0.4.0` GitHub Release tarball until its first npm publish).

## Browser setup

Add `replay()` to `rum.collectors`. rrweb (`@rrweb/record` 2.2.2) loads lazily via dynamic `import()` only when a session is selected to record.

<!-- generated:begin example:rum-replay -->
```ts
export async function initRumWithReplay() {
  return setupRum({
    serviceName: "shop",
    environment: "production",
    endpoint: "/_o11y",
    consent: { initial: "pending" },
    rum: {
      clientToken: "pub-shop",
      collectors: [
        views(),
        errors(),
        replay({
          sampleRate: 0.2,
          onRetain: true,
          privacy: {
            unmask: [".public-copy"],
            mask: [".account-number"],
            block: [".chat-widget"],
          },
        }),
      ],
    },
  });
}
```
<!-- generated:end example:rum-replay -->

Options:
- `sampleRate` (default `1`): deterministic share of sessions selected via `fnv1a32("replay:" + session.id) / 2^32 < sampleRate`.
- `onRetain` (default `false`): buffer the last two closed segments plus the open segment in memory for non-head-sampled sessions and upload them only if an error or frustration retains the session.
- `privacy`: `{ unmask, mask, block }`. Precedence is `block` > `mask` > `unmask` > default mask.

## Privacy guarantees

- Text is masked to `*` by default. Form inputs (`value`, `checked`, `selected`), input events, canvas pixels, fonts, console logs, and non-allowlisted attributes are never recorded.
- Markup alone cannot unmask text; `privacy.unmask` is set in code only, and the gateway still masks all text by default unless the operator also sets `replay.unmasked_text: true` in gateway config.
- Use `[data-o11y-block]` or `privacy.block` around elements whose SVG geometry, `id`/`class`, or URL paths could reveal personal data.
- Remote configuration can only make replay stricter (`enabled: false`, `onRetain: false`, lower `sampleRate`, extra `mask`/`block` selectors, narrowed `unmask`).

## Gateway storage, retention, and erasure

- Enable per app with `replay.enabled: true` and a list/delete-capable `object_store` (`s3` or `filesystem`). Keep S3 buckets unversioned so retention (`replay.retention`, default `720h`) and erasure remove data permanently.
- Serve the internal read/erasure API only on a dedicated cluster-internal listener (`replay.read_listen` + `replay.read_token_file`), never through public ingress.
- `GET /v1/replay/{service}/sessions/{session}` lists segments; `GET .../segments/{n}` returns gzipped JSON; `DELETE .../sessions/{session}` erases all stored objects for the session.
- `o11y.rum.error` and `o11y.rum.frustration` events attach `o11y.rum.replay.segment` to link directly to the segment being recorded.
