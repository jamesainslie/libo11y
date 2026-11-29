/**
 * libo11y RUM for browsers: setupRum over @libo11y/web, and the collectors it runs.
 */

export { type ActionsOptions, actions } from "./actions/collector.ts";
export type { BootstrapEntry } from "./bootstrap/buffer.ts";
export type { RemoteConfigDocument, RemoteConfigLimits } from "./config/clamp.ts";
export {
  type RemoteConfig,
  type RemoteConfigClient,
  type RemoteConfigConnection,
  type RemoteConfigOpenOptions,
  type RemoteConfigOptions,
  type RemoteConfigStorage,
  type RemoteConfigTimers,
  remoteConfig,
} from "./config/remote.ts";
export type * from "./contracts/runtime.ts";
export type {
  SessionDecision,
  SessionEvent,
  SessionManager,
  SessionState,
} from "./contracts/session.ts";
export type { SummaryAccumulator, SummaryCountKey, SummaryView, VitalName } from "./contracts/summary.ts";
export type { ViewEvent, ViewStartOptions, ViewState, ViewTracker } from "./contracts/views.ts";
export { type ErrorsOptions, errors } from "./errors/collector.ts";
export { longAnimationFrames } from "./loaf.ts";
export type {
  AddErrorOptions,
  HttpRequestInfo,
  Rum,
  RumOptions,
  RumSetupOptions,
  RumTelemetry,
} from "./options.ts";
export { type ResourcesOptions, resources } from "./resources/collector.ts";
export { setupRum } from "./setup.ts";
export { VERSION } from "./version.ts";
export { type ViewsOptions, views } from "./views/collector.ts";
export { vitals } from "./vitals/collector.ts";
