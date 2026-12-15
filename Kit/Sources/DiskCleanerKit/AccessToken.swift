import Foundation

/// The secret an MCP client has to send with every request. It lives in a file that only the
/// user can read, so other accounts on this Mac cannot use the server.
public struct AccessToken: Sendable {
    public enum Failure: Error, LocalizedError {
        case cannotWrite(path: String, reason: String)

        public var errorDescription: String? {
            switch self {
            case .cannotWrite(let path, let reason): return "Could not store the access token in \(path): \(reason)"
            }
        }
    }

    public static var defaultURL: URL {
        AuditLog.defaultURL.deletingLastPathComponent().appendingPathComponent("mcp-token")
    }

    public let value: String

    /// Reads the stored token, or creates one if there is none or it is not usable.
    public static func load(from url: URL = defaultURL) throws -> AccessToken {
        if let text = try? String(contentsOf: url, encoding: .utf8) {
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if isWellFormed(value), chmod(url.path, 0o600) == 0 { return AccessToken(value: value) }
        }
        return try regenerate(at: url)
    }

    /// Replaces the stored token. Clients that use the old one are refused from then on.
    public static func regenerate(at url: URL = defaultURL) throws -> AccessToken {
        var generator = SystemRandomNumberGenerator()
        let value = (0 ..< 32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator)) }.joined()
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            throw Failure.cannotWrite(path: url.path, reason: error.localizedDescription)
        }

        // Written to a private file first and then moved into place, so that the token is never
        // readable by others and never half-written.
        let temporary = url.path + "." + UUID().uuidString
        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else {
            throw Failure.cannotWrite(path: url.path, reason: String(cString: strerror(errno)))
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: Data(value.utf8))
            try handle.close()
        } catch {
            unlink(temporary)
            throw Failure.cannotWrite(path: url.path, reason: error.localizedDescription)
        }
        guard rename(temporary, url.path) == 0 else {
            let reason = String(cString: strerror(errno))
            unlink(temporary)
            throw Failure.cannotWrite(path: url.path, reason: reason)
        }
        return AccessToken(value: value)
    }

    /// Whether an `Authorization` header carries this token.
    func matches(authorization header: String?) -> Bool {
        guard let parts = header?.split(separator: " ", omittingEmptySubsequences: true), parts.count == 2,
              parts[0].lowercased() == "bearer" else { return false }
        let given = Array(parts[1].utf8), expected = Array(value.utf8)
        guard given.count == expected.count else { return false }
        // Looks at every byte, so that the time taken does not tell how much was right.
        return zip(given, expected).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    private static func isWellFormed(_ value: String) -> Bool {
        value.utf8.count == 64 && value.allSatisfy { $0.isASCII && $0.isHexDigit }
    }
}
