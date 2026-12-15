import Foundation

/// Locale-independent formatting and parsing used by the MCP interface.
public enum Format {
    /// Decimal units, like Finder: 1 GB = 1,000,000,000 bytes.
    public static func bytes(_ value: Int64) -> String {
        let units = ["B", "KB", "MB", "GB", "TB", "PB"]
        var v = Double(value.magnitude)
        var u = 0
        while v >= 1000, u < units.count - 1 {
            v /= 1000
            u += 1
        }
        let body: String
        if u == 0 {
            body = "\(Int(v)) B"
        } else if v >= 100 {
            body = String(format: "%.0f %@", v, units[u])
        } else if v >= 10 {
            body = String(format: "%.1f %@", v, units[u])
        } else {
            body = String(format: "%.2f %@", v, units[u])
        }
        return value < 0 ? "-" + body : body
    }

    /// Accepts "1500000", "500MB", "1.5 GB", "2GiB".
    public static func parseSize(_ text: String) -> Int64? {
        let s = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard !s.isEmpty else { return nil }
        let numberPart = s.prefix { $0.isNumber || $0 == "." }
        guard let number = Double(numberPart) else { return nil }
        let unit = s.dropFirst(numberPart.count).trimmingCharacters(in: .whitespaces)
        let multiplier: Double
        switch unit {
        case "", "b": multiplier = 1
        case "k", "kb": multiplier = 1e3
        case "m", "mb": multiplier = 1e6
        case "g", "gb": multiplier = 1e9
        case "t", "tb": multiplier = 1e12
        case "kib": multiplier = 1024
        case "mib": multiplier = 1_048_576
        case "gib": multiplier = 1_073_741_824
        case "tib": multiplier = 1_099_511_627_776
        default: return nil
        }
        let result = number * multiplier
        guard result.isFinite, result >= 0, result < 9e18 else { return nil }
        return Int64(result)
    }

    /// Local calendar day, "2024-03-01".
    public static func day(_ date: Date) -> String {
        var t = time_t(date.timeIntervalSince1970)
        var parts = tm()
        localtime_r(&t, &parts)
        return String(format: "%04d-%02d-%02d", Int(parts.tm_year) + 1900, Int(parts.tm_mon) + 1, Int(parts.tm_mday))
    }

    public static func timestamp(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: date)
    }

    /// Accepts "2024-03-01", a full ISO 8601 timestamp, or an age such as
    /// "30d", "8w", "6m", "2y" meaning that long before `now`.
    public static func parseDate(_ text: String, now: Date = Date()) -> Date? {
        let s = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard !s.isEmpty else { return nil }

        if let last = s.last, "dwmy".contains(last), let n = Int(s.dropLast().trimmingCharacters(in: .whitespaces)), n >= 0 {
            let component: Calendar.Component
            switch last {
            case "d": component = .day
            case "w": component = .weekOfYear
            case "m": component = .month
            default: component = .year
            }
            return Calendar.current.date(byAdding: component, value: -n, to: now)
        }

        let parts = s.split(separator: "-")
        if parts.count == 3, s.count == 10, let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]) {
            var c = DateComponents()
            c.year = y
            c.month = m
            c.day = d
            return Calendar.current.date(from: c)
        }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: text.trimmingCharacters(in: .whitespaces)) { return date }
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return iso.date(from: text.trimmingCharacters(in: .whitespaces))
    }
}

/// Expands "~", resolves "." / ".." and drops a trailing slash, without touching symlinks.
public func normalizePath(_ path: String) -> String {
    var p = (path as NSString).expandingTildeInPath
    if !p.hasPrefix("/") { return p }
    var parts: [Substring] = []
    for component in p.split(separator: "/", omittingEmptySubsequences: true) {
        if component == "." { continue }
        if component == ".." {
            if !parts.isEmpty { parts.removeLast() }
            continue
        }
        parts.append(component)
    }
    p = "/" + parts.joined(separator: "/")
    return p
}

/// `realpath(3)`; nil when the path does not exist.
public func resolvedPath(_ path: String) -> String? {
    guard let real = realpath(path, nil) else { return nil }
    defer { free(real) }
    return String(cString: real)
}

final class RWLock {
    private let lock: UnsafeMutablePointer<pthread_rwlock_t>

    init() {
        lock = .allocate(capacity: 1)
        pthread_rwlock_init(lock, nil)
    }

    deinit {
        pthread_rwlock_destroy(lock)
        lock.deallocate()
    }

    func read<T>(_ body: () throws -> T) rethrows -> T {
        pthread_rwlock_rdlock(lock)
        defer { pthread_rwlock_unlock(lock) }
        return try body()
    }

    func write<T>(_ body: () throws -> T) rethrows -> T {
        pthread_rwlock_wrlock(lock)
        defer { pthread_rwlock_unlock(lock) }
        return try body()
    }
}
