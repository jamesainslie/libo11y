/**
 * The slice of Expo Router 58 hook.ts uses, declared here so the workspace does not install Expo.
 * The fixture app (ts/fixtures/expo-app/src/shapes.ts) typechecks NavigationContainerRefLike against
 * the real module, so a change in Expo Router fails there.
 */
declare module "expo-router" {
  export function useNavigationContainerRef(): import("./instrument.ts").NavigationContainerRefLike;
}
