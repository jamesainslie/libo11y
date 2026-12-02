import Darwin
import Foundation

/// The current process as the kernel reports it.
enum Libo11yProcess {
  /// When the kernel started this process, in milliseconds since the Unix epoch, from sysctl's
  /// kinfo_proc (p_starttime). It is earlier than anything the app's code can observe, so app_load
  /// starts there unless the process was prewarmed. The context history records it for every
  /// process, prewarmed or not, so a report is never attributed to the process that delivers it.
  /// Nil when sysctl fails.
  static let startEpochMillis: Double? = {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
    let result = sysctl(&mib, u_int(mib.count), &info, &size, nil, 0)
    guard result == 0, size > 0 else { return nil }
    let start = info.kp_proc.p_un.__p_starttime
    guard start.tv_sec > 0 else { return nil }
    return Double(start.tv_sec) * 1000 + Double(start.tv_usec) / 1000
  }()

  /// Whether iOS prewarmed this process before the person opened the app, so its start is not
  /// when the app started.
  static let prewarmed: Bool = ProcessInfo.processInfo.environment["ActivePrewarm"] == "1"

  /// This process's ID.
  static let pid: Int = Int(getpid())
}
