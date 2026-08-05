import Foundation

/// The authentication headers used for AI providers may contain credentials
/// that Foundation does not automatically strip (for example `x-api-key`).
/// Provider traffic therefore follows redirects only inside the exact origin
/// selected by the user.
struct ProviderHTTPOrigin: Equatable, Sendable {
    let scheme: String
    let host: String
    let port: Int

    init?(_ url: URL) {
        guard url.user == nil, url.password == nil,
              let rawScheme = url.scheme?.lowercased(),
              let rawHost = url.host?.lowercased() else { return nil }
        let defaultPort: Int
        switch rawScheme {
        case "http":
            defaultPort = 80
        case "https":
            defaultPort = 443
        default:
            return nil
        }
        scheme = rawScheme
        host = rawHost
        port = url.port ?? defaultPort
    }

    static func redirectIsSameOrigin(from source: URL?, to destination: URL?) -> Bool {
        guard let source, let destination,
              let sourceOrigin = ProviderHTTPOrigin(source),
              let destinationOrigin = ProviderHTTPOrigin(destination) else {
            return false
        }
        return sourceOrigin == destinationOrigin
    }
}

final class SameOriginProviderRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let shared = SameOriginProviderRedirectDelegate()

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard ProviderHTTPOrigin.redirectIsSameOrigin(
            from: response.url,
            to: request.url
        ) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

enum SecureProviderURLSession {
    static func make(
        requestTimeout: TimeInterval,
        resourceTimeout: TimeInterval
    ) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = resourceTimeout
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(
            configuration: configuration,
            delegate: SameOriginProviderRedirectDelegate.shared,
            delegateQueue: nil
        )
    }
}
