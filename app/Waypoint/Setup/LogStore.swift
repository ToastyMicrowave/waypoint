import Foundation

/// Last few hundred log lines from the Rust core and the app, viewable in Setup.
/// Exists because when the phone is away from the Mac there is no Console.app.
final class LogStore: @unchecked Sendable {
    static let shared = LogStore()
    private let lock = NSLock()
    private var lines: [String] = []
    private let max = 300
    private let fmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    func append(_ s: String) {
        let line = "\(fmt.string(from: Date())) \(s)"
        lock.lock(); defer { lock.unlock() }
        lines.append(line)
        if lines.count > max { lines.removeFirst(lines.count - max) }
    }

    var text: String {
        lock.lock(); defer { lock.unlock() }
        return lines.joined(separator: "\n")
    }
}
