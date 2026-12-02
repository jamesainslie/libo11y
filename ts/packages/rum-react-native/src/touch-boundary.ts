/**
 * RumTouchBoundary: the one view at the root of an app whose touch events taps() records. It is a
 * plain View that fills its parent and listens to touchstart, touchend and touchcancel as they
 * bubble. It never asks to become the responder, so it changes no gesture, press or scroll. The
 * only module that renders React Native components, so node tests never load it (boundary.test.ts
 * enforces that).
 */
import { createElement, type ReactElement, type ReactNode } from "react";
import { type StyleProp, View, type ViewStyle } from "react-native";
import { dispatchTouch, type TouchEventLike } from "./taps.ts";

/** Props of RumTouchBoundary. */
export interface RumTouchBoundaryProps {
  /** The app. */
  readonly children?: ReactNode;
  /** Style after the boundary's own flex: 1. */
  readonly style?: StyleProp<ViewStyle>;
}

const FILL: ViewStyle = { flex: 1 };
const onTouchStart = (e: TouchEventLike): void => dispatchTouch("start", e);
const onTouchEnd = (e: TouchEventLike): void => dispatchTouch("end", e);
const onTouchCancel = (e: TouchEventLike): void => dispatchTouch("cancel", e);

/**
 * Wraps the app so taps() sees its touches: render it once, around everything the user can touch,
 * inside any provider that must stay outermost. Without it taps() records nothing. Touches reach
 * it only while taps() runs, that is while consent is granted.
 */
export function RumTouchBoundary(props: RumTouchBoundaryProps): ReactElement {
  return createElement(
    View,
    {
      style: props.style === undefined ? FILL : [FILL, props.style],
      collapsable: false,
      onTouchStart,
      onTouchEnd,
      onTouchCancel,
    },
    props.children,
  );
}
