import CryptoKit
import Foundation
import MetricKit

/// Keeps MetricKit's crash and hang reports, and the history of what JavaScript said was current,
/// under Application Support/libo11y:
///
/// - `recording`: present while RUM records under consent, holding when recording was switched on
///   (epoch milliseconds). Without it, reports are dropped as they arrive, and so is a report whose
///   payload ended before that time, so a report is kept only when its process could have had
///   consent. Switching it off also deletes the reports, the history and the tombstones.
/// - `acknowledged.json`: the IDs of the reports JavaScript acknowledged in the last 8 days, so a
///   report MetricKit delivers again (pastDiagnosticPayloads) is not kept twice.
/// - `diagnostics/<id>.json`: one file per report, id the SHA-256 of MetricKit's JSON for it, so a
///   report delivered twice is kept once. At most 32, none older than 7 days.
/// - `context.json`: the last 64 context entries JavaScript wrote, each with this process's ID and
///   start time added, so a report from an earlier launch maps to the session and screen it
///   happened in.
///
/// Every file operation runs on one serial queue.
final class Libo11yDiagnostics: NSObject, MXMetricManagerSubscriber {
  static let shared = Libo11yDiagnostics()

  private static let maxReports = 32
  private static let maxHistory = 64
  private static let maxAge: TimeInterval = 7 * 24 * 60 * 60
  private static let maxTombstones = 256
  private static let tombstoneAge: Double = 8 * 24 * 60 * 60 * 1000

  private let queue = DispatchQueue(label: "ing.o11y.libo11y.diagnostics")
  private var started = false
  private let fm = FileManager.default

  private lazy var root: URL? = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
    .appendingPathComponent("libo11y", isDirectory: true)
  private var reportsDir: URL? { root?.appendingPathComponent("diagnostics", isDirectory: true) }
  private var historyFile: URL? { root?.appendingPathComponent("context.json", isDirectory: false) }
  private var recordingFile: URL? { root?.appendingPathComponent("recording", isDirectory: false) }
  private var tombstoneFile: URL? { root?.appendingPathComponent("acknowledged.json", isDirectory: false) }

  /// Subscribes to MetricKit once per process and keeps the reports it delivered before this.
  func start() {
    let first: Bool = queue.sync {
      if started { return false }
      started = true
      return true
    }
    guard first else { return }
    MXMetricManager.shared.add(self)
    // Reading the payloads MetricKit delivered earlier parses them, so it runs on the queue, not on
    // the thread that creates the module.
    queue.async { [self] in
      storeOnQueue(MXMetricManager.shared.pastDiagnosticPayloads)
    }
  }

  // MARK: MXMetricManagerSubscriber

  func didReceive(_ payloads: [MXDiagnosticPayload]) {
    store(payloads)
  }

  // MARK: JavaScript

  func setRecording(_ on: Bool) {
    queue.sync {
      guard let root = root, let flag = recordingFile else { return }
      if on {
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        // Telemetry that waits on this device is not for a restored backup of it.
        var dir = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        if !fm.fileExists(atPath: flag.path) {
          let since = String(Date().timeIntervalSince1970 * 1000)
          fm.createFile(atPath: flag.path, contents: since.data(using: .utf8))
        }
      } else {
        try? fm.removeItem(at: flag)
        if let dir = reportsDir { try? fm.removeItem(at: dir) }
        if let file = historyFile { try? fm.removeItem(at: file) }
        if let file = tombstoneFile { try? fm.removeItem(at: file) }
      }
    }
  }

  func recordContext(_ json: String) {
    queue.async { [self] in
      guard isRecording(), let file = historyFile,
        let data = json.data(using: .utf8),
        var entry = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
      else { return }
      entry["pid"] = Libo11yProcess.pid
      if let start = Libo11yProcess.startEpochMillis { entry["processStart"] = start }
      var history = readHistory()
      history.append(entry)
      if history.count > Self.maxHistory { history.removeFirst(history.count - Self.maxHistory) }
      if let out = try? JSONSerialization.data(withJSONObject: history) {
        try? out.write(to: file, options: .atomic)
      }
    }
  }

  func contextHistory() -> String {
    queue.sync {
      guard let file = historyFile, let data = try? Data(contentsOf: file) else { return "[]" }
      return String(data: data, encoding: .utf8) ?? "[]"
    }
  }

  func pendingDiagnostics() -> String {
    queue.sync {
      var reports: [[String: Any]] = []
      for url in reportFiles() {
        guard let data = try? Data(contentsOf: url),
          var report = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { continue }
        report["id"] = url.deletingPathExtension().lastPathComponent
        reports.append(report)
      }
      reports.sort { ($0["begin"] as? Double ?? 0) < ($1["begin"] as? Double ?? 0) }
      guard let out = try? JSONSerialization.data(withJSONObject: reports) else { return "[]" }
      return String(data: out, encoding: .utf8) ?? "[]"
    }
  }

  func acknowledge(_ ids: [String]) {
    queue.async { [self] in
      guard let dir = reportsDir else { return }
      let valid = ids.filter(Self.isReportID)
      for id in valid {
        try? fm.removeItem(at: dir.appendingPathComponent("\(id).json", isDirectory: false))
      }
      guard isRecording(), let file = tombstoneFile, !valid.isEmpty else { return }
      let now = Date().timeIntervalSince1970 * 1000
      var tombstones = readTombstones().filter { now - $0.value < Self.tombstoneAge }
      for id in valid { tombstones[id] = now }
      if tombstones.count > Self.maxTombstones {
        let keep = tombstones.sorted { $0.value > $1.value }.prefix(Self.maxTombstones)
        tombstones = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
      }
      if let out = try? JSONSerialization.data(withJSONObject: tombstones) {
        try? out.write(to: file, options: .atomic)
      }
    }
  }

  // MARK: Storage

  private static func isReportID(_ id: String) -> Bool {
    !id.isEmpty && id.count <= 64 && id.allSatisfy { $0.isHexDigit }
  }

  private func isRecording() -> Bool {
    guard let flag = recordingFile else { return false }
    return fm.fileExists(atPath: flag.path)
  }

  /// When recording was switched on, epoch milliseconds; nil when it is off.
  private func recordingSince() -> Double? {
    guard let flag = recordingFile, let data = fm.contents(atPath: flag.path) else { return nil }
    return Double(String(data: data, encoding: .utf8) ?? "") ?? 0
  }

  /// The acknowledged report IDs, with when each was acknowledged.
  private func readTombstones() -> [String: Double] {
    guard let file = tombstoneFile, let data = try? Data(contentsOf: file),
      let map = (try? JSONSerialization.jsonObject(with: data)) as? [String: Double]
    else { return [:] }
    return map
  }

  private func readHistory() -> [[String: Any]] {
    guard let file = historyFile, let data = try? Data(contentsOf: file),
      let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]]
    else { return [] }
    return list
  }

  private func reportFiles() -> [URL] {
    guard let dir = reportsDir,
      let urls = try? fm.contentsOfDirectory(
        at: dir, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles])
    else { return [] }
    return urls.filter { $0.pathExtension == "json" }
  }

  private func store(_ payloads: [MXDiagnosticPayload]) {
    guard !payloads.isEmpty else { return }
    queue.async { [self] in storeOnQueue(payloads) }
  }

  /// Keeps the crash and hang reports of payloads. Runs on the queue.
  private func storeOnQueue(_ payloads: [MXDiagnosticPayload]) {
    guard !payloads.isEmpty else { return }
    do {
      guard let since = recordingSince(), let dir = reportsDir else { return }
      try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
      let acknowledged = readTombstones()
      for payload in payloads {
        let begin = payload.timeStampBegin.timeIntervalSince1970 * 1000
        let end = payload.timeStampEnd.timeIntervalSince1970 * 1000
        // A payload that ended before recording was switched on is about a process without consent.
        if end < since { continue }
        for crash in payload.crashDiagnostics ?? [] {
          write(
            report(crash: crash, begin: begin, end: end), json: crash.jsonRepresentation(), in: dir,
            skipping: acknowledged)
        }
        for hang in payload.hangDiagnostics ?? [] {
          write(
            report(hang: hang, begin: begin, end: end), json: hang.jsonRepresentation(), in: dir,
            skipping: acknowledged)
        }
      }
      prune()
    }
  }

  /// The ID of a report: the SHA-256 of MetricKit's JSON for it, re-serialised with sorted keys, so
  /// the same report delivered twice has one ID whatever order the keys came in.
  private static func reportID(_ json: Data) -> String {
    var canonical = json
    if let object = try? JSONSerialization.jsonObject(with: json),
      let sorted = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    {
      canonical = sorted
    }
    return SHA256.hash(data: canonical).prefix(16).map { String(format: "%02x", $0) }.joined()
  }

  private func write(_ report: [String: Any], json: Data, in dir: URL, skipping acknowledged: [String: Double]) {
    let id = Self.reportID(json)
    let url = dir.appendingPathComponent("\(id).json", isDirectory: false)
    guard acknowledged[id] == nil, !fm.fileExists(atPath: url.path),
      let data = try? JSONSerialization.data(withJSONObject: report)
    else { return }
    try? data.write(to: url, options: .atomic)
  }

  /// Deletes reports older than maxAge, then the oldest beyond maxReports.
  private func prune() {
    let now = Date()
    var kept: [(URL, Date)] = []
    for url in reportFiles() {
      let modified =
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? now
      if now.timeIntervalSince(modified) > Self.maxAge {
        try? fm.removeItem(at: url)
      } else {
        kept.append((url, modified))
      }
    }
    kept.sort { $0.1 > $1.1 }
    for (url, _) in kept.dropFirst(Self.maxReports) {
      try? fm.removeItem(at: url)
    }
  }

  // MARK: Reports

  private func base(_ d: MXDiagnostic, kind: String, begin: Double, end: Double, tree: MXCallStackTree)
    -> [String: Any]
  {
    var report: [String: Any] = [
      "kind": kind,
      "begin": begin,
      "end": end,
      "appVersion": d.applicationVersion,
      "appBuild": d.metaData.applicationBuildVersion,
      "osVersion": d.metaData.osVersion,
    ]
    // iOS 17 and later name the process the report is about; reading it from the JSON keeps the
    // module building against every SDK.
    if let meta = (try? JSONSerialization.jsonObject(with: d.metaData.jsonRepresentation())) as? [String: Any],
      let pid = meta["pid"] as? Int
    {
      report["pid"] = pid
    }
    if let stack = (try? JSONSerialization.jsonObject(with: tree.jsonRepresentation())) as? [String: Any] {
      report["callStackTree"] = Self.attributedThreadOnly(stack)
    }
    return report
  }

  /// The tree with only the thread MetricKit attributes the report to (else the first), the one
  /// stack the JavaScript side reads, so a report holds one thread and not all of them.
  private static func attributedThreadOnly(_ tree: [String: Any]) -> [String: Any] {
    guard let stacks = tree["callStacks"] as? [[String: Any]], !stacks.isEmpty else { return tree }
    let attributed = stacks.first { ($0["threadAttributed"] as? Bool) == true } ?? stacks[0]
    var out = tree
    out["callStacks"] = [attributed]
    return out
  }

  private func report(crash: MXCrashDiagnostic, begin: Double, end: Double) -> [String: Any] {
    var report = base(crash, kind: "crash", begin: begin, end: end, tree: crash.callStackTree)
    if let v = crash.exceptionType { report["exceptionType"] = v.intValue }
    if let v = crash.exceptionCode { report["exceptionCode"] = v.intValue }
    if let v = crash.signal { report["signal"] = v.intValue }
    if let v = crash.terminationReason { report["terminationReason"] = v }
    if #available(iOS 17.0, *), let reason = crash.exceptionReason {
      report["objcName"] = reason.exceptionName
      report["objcMessage"] = reason.composedMessage
    }
    return report
  }

  private func report(hang: MXHangDiagnostic, begin: Double, end: Double) -> [String: Any] {
    var report = base(hang, kind: "hang", begin: begin, end: end, tree: hang.callStackTree)
    report["hangSeconds"] = hang.hangDuration.converted(to: .seconds).value
    return report
  }
}
