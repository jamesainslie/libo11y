import CryptoKit
import Foundation
import MetricKit

/// Keeps MetricKit's crash and hang reports, and the history of what JavaScript said was current,
/// under Application Support/libo11y:
///
/// - `recording`: present while RUM records under consent, holding when recording was switched on
///   (epoch milliseconds). Without it, reports are dropped as they arrive, and so is a report whose
///   payload ended before that time. A report is kept only when it names its process (iOS 17 and
///   later) and `context.json` holds an entry that process wrote at or before the payload began,
///   which it does only while RUM records under consent; any other report is dropped, because
///   nothing shows its process had consent for the whole window it may have happened in. Switching it off also deletes the reports, the history and the tombstones.
/// - `acknowledged.json`: the IDs of the reports JavaScript acknowledged in the last 8 days, so a
///   report MetricKit delivers again (pastDiagnosticPayloads) is not kept twice.
/// - `diagnostics/<id>.json`: one file per report, id the SHA-256 of MetricKit's JSON for it and of
///   where it was in its payload (the payload's time range, the report's kind and index), so a
///   report delivered twice is kept once and two reports alike are kept apart. At most 32, none
///   older than 7 days.
/// - `context.json`: the last 64 context entries JavaScript wrote, each with this process's ID,
///   start time and first consented write added, so a report from an earlier launch maps to the
///   session and screen it happened in, and its process's consent outlasts its first entry.
/// - `cleanup-pending`: present while a cleanup has not deleted everything. The module then keeps
///   and reads back nothing, and recording cannot be switched on until a retried cleanup succeeds.
///
/// Every file operation runs on one serial queue, and none of them on the JavaScript thread.
final class Libo11yDiagnostics: NSObject, MXMetricManagerSubscriber {
  static let shared = Libo11yDiagnostics()

  private static let maxReports = 32
  private static let maxHistory = 64
  private static let maxAge: TimeInterval = 7 * 24 * 60 * 60
  private static let maxTombstones = 256
  private static let tombstoneAge: Double = 8 * 24 * 60 * 60 * 1000
  /// What a cleanup that could not write its marker leaves in the flag, so it holds no time.
  private static let invalidFlag = "cleanup-pending"
  /// How far after its payload ended a process may have started and still be the report's.
  private static let slackMillis: Double = 60_000
  /// At most this many bytes of reports go to JavaScript in one call; the rest wait for the next.
  private static let maxBatchBytes = 512 * 1024

  private let queue = DispatchQueue(label: "ing.o11y.libo11y.diagnostics")
  private var started = false
  /// Set by setRecording(false): this process keeps nothing more, even when deleting the flag
  /// failed. A later setRecording(true) clears it.
  private var off = false
  /// When this process first wrote context under consent, epoch milliseconds, stamped on every
  /// entry it writes so the time outlasts that first entry in the rolling history. Cleared by
  /// setRecording(false).
  private var consentSince: Double?
  private let fm = FileManager.default

  private lazy var root: URL? = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
    .appendingPathComponent("libo11y", isDirectory: true)
  private var reportsDir: URL? { root?.appendingPathComponent("diagnostics", isDirectory: true) }
  private var historyFile: URL? { root?.appendingPathComponent("context.json", isDirectory: false) }
  private var recordingFile: URL? { root?.appendingPathComponent("recording", isDirectory: false) }
  private var tombstoneFile: URL? { root?.appendingPathComponent("acknowledged.json", isDirectory: false) }
  /// Present from the start of a cleanup until it deleted everything. While it is, the module
  /// keeps nothing, reads nothing back, and cannot be switched on before the cleanup succeeds.
  private var cleanupFile: URL? { root?.appendingPathComponent("cleanup-pending", isDirectory: false) }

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

  /// Runs on the module's async function queue, not the JavaScript thread, and returns once done,
  /// so JavaScript can wait for the deletion a revoke needs. Off throws when a file could not be
  /// deleted; the module records nothing more in this process anyway, keeps the cleanup pending on
  /// disk, and On throws until a cleanup it retries succeeds.
  func setRecording(_ on: Bool) throws {
    try queue.sync {
      guard let root = root, let flag = recordingFile else { return }
      if on {
        // Recording that a failed delete left behind is not this consent's: finish deleting first.
        if off || cleanupPending() || flagInvalid() { try cleanUp() }
        off = false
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
        off = true
        consentSince = nil
        try cleanUp()
      }
    }
  }

  private func cleanupPending() -> Bool {
    guard let marker = cleanupFile else { return false }
    return fm.fileExists(atPath: marker.path)
  }

  /// Deletes the flag, the reports, the history and the tombstones, with the cleanup marked pending
  /// on disk until all of them are gone. Throws naming what it could not delete. Runs on the queue.
  private func cleanUp() throws {
    guard let root = root, let marker = cleanupFile else { return }
    try? fm.createDirectory(at: root, withIntermediateDirectories: true)
    // Without the marker on disk, the flag is invalidated instead, so a later launch cannot take
    // it for consent and must clean up first.
    if !cleanupPending(), !fm.createFile(atPath: marker.path, contents: Data()), let flag = recordingFile,
      fm.fileExists(atPath: flag.path)
    {
      try? Data(Self.invalidFlag.utf8).write(to: flag, options: .atomic)
    }
    var failed: [String] = []
    for url in [recordingFile, reportsDir, historyFile, tombstoneFile].compactMap({ $0 })
    where fm.fileExists(atPath: url.path) {
      do {
        try fm.removeItem(at: url)
      } catch {
        failed.append(url.lastPathComponent)
      }
    }
    if failed.isEmpty, cleanupPending() {
      do {
        try fm.removeItem(at: marker)
      } catch {
        failed.append(marker.lastPathComponent)
      }
    }
    if !failed.isEmpty { throw CleanupFailed(files: failed) }
  }

  /// What setRecording(false) could not delete.
  struct CleanupFailed: Error, CustomStringConvertible {
    let files: [String]
    var description: String { "libo11y: could not delete \(files.joined(separator: ", "))" }
  }

  /// Appends one entry while recording, and returns whether it did.
  func recordContext(_ json: String) -> Bool {
    queue.sync {
      guard isRecording(), let file = historyFile,
        let data = json.data(using: .utf8),
        var entry = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
      else { return false }
      entry["pid"] = Libo11yProcess.pid
      if let start = Libo11yProcess.startEpochMillis { entry["processStart"] = start }
      let since = consentSince ?? (entry["at"] as? Double) ?? Date().timeIntervalSince1970 * 1000
      entry["since"] = since
      var history = readHistory()
      history.append(entry)
      if history.count > Self.maxHistory { history.removeFirst(history.count - Self.maxHistory) }
      guard let out = try? JSONSerialization.data(withJSONObject: history),
        (try? out.write(to: file, options: .atomic)) != nil
      else { return false }
      consentSince = since
      return true
    }
  }

  func contextHistory() -> String {
    queue.sync {
      guard !off, !cleanupPending(), let file = historyFile, let data = try? Data(contentsOf: file)
      else { return "[]" }
      return String(data: data, encoding: .utf8) ?? "[]"
    }
  }

  /// The kept reports, oldest first, up to maxBatchBytes of them (always at least one).
  func pendingDiagnostics() -> String {
    queue.sync {
      if off || cleanupPending() { return "[]" }
      var reports: [[String: Any]] = []
      var bytes = 0
      for url in reportFiles().sorted(by: { modified($0) < modified($1) }) {
        guard let data = try? Data(contentsOf: url) else { continue }
        if !reports.isEmpty && bytes + data.count > Self.maxBatchBytes { break }
        guard var report = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { continue }
        report["id"] = url.deletingPathExtension().lastPathComponent
        reports.append(report)
        bytes += data.count
      }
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
    recordingSince() != nil
  }

  /// When recording was switched on, epoch milliseconds; nil when it is off.
  private func recordingSince() -> Double? {
    guard !off, !cleanupPending() else { return nil }
    return flagSince()
  }

  /// The time the flag holds; nil when there is no flag or it holds none, as an invalidated one.
  private func flagSince() -> Double? {
    guard let flag = recordingFile, let data = fm.contents(atPath: flag.path) else { return nil }
    return Double(String(data: data, encoding: .utf8) ?? "")
  }

  /// Whether a flag is there that holds no time: one a cleanup invalidated.
  private func flagInvalid() -> Bool {
    guard let flag = recordingFile else { return false }
    return fm.fileExists(atPath: flag.path) && flagSince() == nil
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

  private func modified(_ url: URL) -> Date {
    (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
  }

  /// The context entries of the processes that recorded under consent, by process ID: each
  /// entry's process start and the earliest its process is known to have had consent, when it was
  /// written or the first consent stamped on it. An entry without a start counts as one from any
  /// time.
  private func consentedProcesses() -> [Int: [(start: Double, at: Double)]] {
    var out: [Int: [(start: Double, at: Double)]] = [:]
    for entry in readHistory() {
      guard let pid = entry["pid"] as? Int, let at = entry["at"] as? Double else { continue }
      let first = min(at, entry["since"] as? Double ?? at)
      out[pid, default: []].append((start: entry["processStart"] as? Double ?? 0, at: first))
    }
    return out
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
      let consented = consentedProcesses()
      for payload in payloads {
        let begin = payload.timeStampBegin.timeIntervalSince1970 * 1000
        let end = payload.timeStampEnd.timeIntervalSince1970 * 1000
        // A payload that ended before recording was switched on is about a process without consent.
        if end < since { continue }
        let keep = { (report: [String: Any], json: Data, occurrence: String) in
          // The report may have happened anywhere in its payload's window, so only one whose
          // process, by its ID, wrote context at or before the window began is known to have had
          // consent for all of it. The process is the latest with that ID to start before the
          // end; the slack allows only for clocks in telling it from an earlier one.
          guard let pid = report["pid"] as? Int, let entries = consented[pid],
            let start = entries.map({ $0.start }).filter({ $0 <= end + Self.slackMillis }).max(),
            entries.contains(where: { $0.start == start && $0.at <= begin })
          else { return }
          self.write(report, json: json, occurrence: occurrence, in: dir, skipping: acknowledged)
        }
        for (i, crash) in (payload.crashDiagnostics ?? []).enumerated() {
          keep(report(crash: crash, begin: begin, end: end), crash.jsonRepresentation(), "\(begin) \(end) crash \(i)")
        }
        for (i, hang) in (payload.hangDiagnostics ?? []).enumerated() {
          keep(report(hang: hang, begin: begin, end: end), hang.jsonRepresentation(), "\(begin) \(end) hang \(i)")
        }
      }
      prune()
    }
  }

  /// The ID of a report: the SHA-256 of MetricKit's JSON for it, re-serialised with sorted keys, and
  /// of its occurrence, where it is in its payload. The same report delivered twice has one ID
  /// whatever order the keys came in; two reports alike, as two identical hangs, have two.
  private static func reportID(_ json: Data, occurrence: String) -> String {
    var canonical = json
    if let object = try? JSONSerialization.jsonObject(with: json),
      let sorted = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    {
      canonical = sorted
    }
    canonical.append(Data("\n\(occurrence)".utf8))
    return SHA256.hash(data: canonical).prefix(16).map { String(format: "%02x", $0) }.joined()
  }

  private func write(
    _ report: [String: Any], json: Data, occurrence: String, in dir: URL, skipping acknowledged: [String: Double]
  ) {
    let id = Self.reportID(json, occurrence: occurrence)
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
