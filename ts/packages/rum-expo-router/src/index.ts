/**
 * Expo Router adapter for `@libo11y/rum-react-native`: screens named by route template, such as
 * /projects/[id]/rooms, a view started on each new screen, and the screen marked rendered when its
 * navigation state is committed (or by the screen itself).
 */
export { useExpoRouterRum } from "./hook.ts";
export {
  type ExpoRouterOptions,
  instrumentExpoRouter,
  type LaunchTracker,
  type NavigationContainerRefLike,
  type NavigationStateLike,
  type RouteLike,
  routeTemplate,
  trackLaunch,
} from "./instrument.ts";
export { VERSION } from "./version.ts";
