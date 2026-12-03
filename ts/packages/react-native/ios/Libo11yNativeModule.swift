import ExpoModulesCore

/// The libo11y native module, ABI 1: the process start time from the kernel, and the crash and hang
/// reports MetricKit delivers, kept on disk until JavaScript acknowledges them. The JavaScript side is
/// src/native.ts in @libo11y/react-native, which finds the module through
/// globalThis.expo.modules.Libo11yNative and works without it.
///
/// Writes go to a serial queue and return at once. setRecording and the two reads,
/// contextHistory and pendingDiagnostics, are async functions, so the JavaScript thread never
/// waits on MetricKit's work or the disk, and a revoke can wait for the deletion. Strings carry
/// JSON both ways, so the JavaScript side validates every field.
public final class Libo11yNativeModule: Module {
  public func definition() -> ModuleDefinition {
    Name("Libo11yNative")

    OnCreate {
      Libo11yDiagnostics.shared.start()
    }

    Function("abi") { () -> Int in
      return 1
    }

    Function("processStart") { () -> Double? in
      return Libo11yProcess.startEpochMillis
    }

    Function("prewarmed") { () -> Bool in
      return Libo11yProcess.prewarmed
    }

    AsyncFunction("setRecording") { (on: Bool) in
      Libo11yDiagnostics.shared.setRecording(on)
    }

    Function("recordContext") { (json: String) in
      Libo11yDiagnostics.shared.recordContext(json)
    }

    AsyncFunction("contextHistory") { () -> String in
      return Libo11yDiagnostics.shared.contextHistory()
    }

    AsyncFunction("pendingDiagnostics") { () -> String in
      return Libo11yDiagnostics.shared.pendingDiagnostics()
    }

    Function("acknowledgeDiagnostics") { (ids: [String]) in
      Libo11yDiagnostics.shared.acknowledge(ids)
    }
  }
}
