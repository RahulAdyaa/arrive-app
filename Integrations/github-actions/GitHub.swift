import Foundation
import Security

struct RunTarget {
    static let service = "local.arrive.github-actions"
    let repository: String
    let id: Int64
    let endpoint: URL

    init?(_ repository: String, _ run: String) {
        let parts = repository.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, (1...39).contains(parts[0].count), (1...100).contains(parts[1].count),
              parts[1] != ".", parts[1] != "..", !parts[0].hasPrefix("-"), !parts[0].hasSuffix("-"),
              parts[0].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }),
              parts[1].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }),
              let id = Int64(run), id > 0, String(id) == run,
              let url = URL(string: "https://api.github.com/repos/\(repository)/actions/runs/\(id)")
        else { return nil }
        self.repository = repository.lowercased()
        self.id = id
        endpoint = url
    }

    // The owner creates this generic password manually. No environment,
    // command-line or file fallback. Limit the lookup to this repository.
    func keychainPassword(read: (CFDictionary) -> Data? = RunTarget.readPassword) throws -> String {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: Self.service,
            kSecAttrAccount: repository, kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne
        ]
        guard let bytes = read(query as CFDictionary), !bytes.isEmpty,
              bytes.allSatisfy({ (33...126).contains($0) }),
              let credential = String(data: bytes, encoding: .utf8)
        else { throw FollowError.keychain }
        return credential
    }

    private static func readPassword(_ query: CFDictionary) -> Data? {
        var value: CFTypeRef?
        guard SecItemCopyMatching(query, &value) == errSecSuccess else { return nil }
        return value as? Data
    }

    func request(etag: String?, credential: String?) -> URLRequest {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.setValue("Arrive-Actions", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2026-03-10", forHTTPHeaderField: "X-GitHub-Api-Version")
        if let credential {
            request.setValue("Bearer " + credential, forHTTPHeaderField: "Authorization")
        }
        if let etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        return request
    }
}

/// A redirect must never forward the credential or change the selected run.
final class GitHub: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForResource = 4
        return URLSession(configuration: configuration, delegate: GitHub(), delegateQueue: nil)
    }

    static func fetch(_ request: URLRequest, using session: URLSession) async throws -> Page {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.url == request.url else {
            throw FollowError.invalidResponse
        }
        return Page(http: http, body: data)
    }
}

struct Page {
    let http: HTTPURLResponse
    let body: Data

    var etag: String? {
        guard let tag = http.value(forHTTPHeaderField: "ETag"), !tag.isEmpty,
              tag.utf8.count <= 512, !tag.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 })
        else { return nil }
        return tag
    }

    /// Respect both deadlines if GitHub supplies both. A plain 403 without
    /// evidence of throttling is a permissions error, not a reason to poll.
    func rateDelay(at now: Date, failures: Int) throws -> TimeInterval? {
        let remaining = http.value(forHTTPHeaderField: "X-RateLimit-Remaining")
        let retry = http.value(forHTTPHeaderField: "Retry-After")
        let exhausted = remaining == "0"
        let limited = http.statusCode == 429 || (http.statusCode == 403 && (
            retry != nil || exhausted || String(decoding: body.prefix(2048), as: UTF8.self)
                .localizedCaseInsensitiveContains("rate limit")))
        let retryable = http.statusCode == 408 || (500...599).contains(http.statusCode)
        guard limited || exhausted || (retryable && retry != nil) else { return nil }

        var delay: TimeInterval = 0
        if let retry {
            if let seconds = Int(retry), seconds >= 0 {
                delay = Double(seconds)
            } else {
                let format = DateFormatter()
                format.locale = Locale(identifier: "en_US_POSIX")
                format.timeZone = TimeZone(secondsFromGMT: 0)
                format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
                if let date = format.date(from: retry) { delay = date.timeIntervalSince(now) }
            }
        }
        if exhausted, let reset = http.value(forHTTPHeaderField: "X-RateLimit-Reset"),
           let seconds = Int64(reset) {
            delay = max(delay, Double(seconds) - now.timeIntervalSince1970 + 1)
        }
        // Avoid overflow in Task.sleep, and never retry before a long deadline.
        guard delay <= 86_400 else { throw FollowError.rateLimit }
        let fallback = 60 * (1 << min(failures, 5))
        return max(delay > 0 ? ceil(delay) : Double(fallback), failures == 0 ? 1 : Double(fallback))
    }
}
