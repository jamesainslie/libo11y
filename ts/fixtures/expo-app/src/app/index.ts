import { router } from "expo-router";
import { createElement, type ReactElement } from "react";
import { Pressable, Text } from "react-native";

/** The home screen: one labelled button that opens a project's rooms. */
export default function Home(): ReactElement {
  return createElement(
    Pressable,
    { accessibilityLabel: "Open rooms", onPress: () => router.push("/projects/42/rooms") },
    createElement(Text, null, "Kitchen for Jane"),
  );
}
