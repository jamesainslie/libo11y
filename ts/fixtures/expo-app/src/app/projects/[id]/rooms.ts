import { createElement, type ReactElement } from "react";
import { Text } from "react-native";

/** A project's rooms. */
export default function Rooms(): ReactElement {
  return createElement(Text, null, "rooms");
}
