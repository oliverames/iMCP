import Foundation
import Logging
import MCP

/// The few files that the public endpoint serves to anyone, without a token:
/// the app icon, so that a connector list such as claude.ai's shows iMCP's icon for the domain,
/// and a short page at `/` that names the icon for crawlers that read the page first.
///
/// Nothing here reveals anything about the Mac or its data.
enum PublicSite {
    /// Public paths and the bundled file that answers each one.
    static let iconFiles: [String: (resource: String, ext: String, contentType: String)] = [
        "/favicon.ico": ("imcp-favicon", "ico", "image/x-icon"),
        "/apple-touch-icon.png": ("imcp-apple-touch-icon", "png", "image/png"),
        "/apple-touch-icon-precomposed.png": ("imcp-apple-touch-icon", "png", "image/png"),
        "/icon-192.png": ("imcp-icon-192", "png", "image/png"),
        "/icon-512.png": ("imcp-icon-512", "png", "image/png"),
    ]

    static func handles(path: String) -> Bool {
        path == "/" || iconFiles[path] != nil
    }

    /// The response for a public site path, or `nil` when the path isn't one.
    static func response(
        for message: HTTPRequestMessage,
        bundle: Bundle = .main
    ) -> ServedResponse? {
        guard handles(path: message.path) else { return nil }
        guard message.method == "GET" || message.method == "HEAD" else {
            return .raw(status: 405, headers: ["Allow": "GET, HEAD"], body: Data())
        }
        let isHead = message.method == "HEAD"
        if message.path == "/" {
            let body = Data(homePage.utf8)
            return .raw(
                status: 200,
                headers: [
                    "Content-Type": "text/html; charset=utf-8",
                    "Cache-Control": "public, max-age=3600",
                    "X-Content-Type-Options": "nosniff",
                ],
                body: isHead ? Data() : body
            )
        }
        guard let file = iconFiles[message.path],
            let url = bundle.url(forResource: file.resource, withExtension: file.ext),
            let data = try? Data(contentsOf: url)
        else {
            return .raw(status: 404, headers: [:], body: Data())
        }
        return .raw(
            status: 200,
            headers: [
                "Content-Type": file.contentType,
                "Cache-Control": "public, max-age=86400",
                "X-Content-Type-Options": "nosniff",
            ],
            body: isHead ? Data() : data
        )
    }

    static let homePage = """
        <!doctype html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>iMCP+</title>
        <link rel="icon" href="/favicon.ico" sizes="any">
        <link rel="icon" type="image/png" sizes="192x192" href="/icon-192.png">
        <link rel="icon" type="image/png" sizes="512x512" href="/icon-512.png">
        <link rel="apple-touch-icon" href="/apple-touch-icon.png">
        </head>
        <body><p>iMCP+</p></body>
        </html>
        """
}

/// How iMCP names and draws itself in the `serverInfo` of an `initialize` result.
///
/// MCP 2025-11-25 lets a server send `title`, `websiteUrl` and `icons` there,
/// and the Swift SDK's `Server` can't set them,
/// so ``IdentityTransport`` adds them to the result as it leaves.
/// The icon URLs name the public host that the client reached,
/// so that they resolve for whoever fetches them.
enum ServerIdentity {
    static let title = "iMCP+"

    /// The icons that the public site serves, largest first.
    static let iconPaths: [(path: String, size: Int)] = [("/icon-512.png", 512), ("/icon-192.png", 192)]

    /// The `https://host` that serves iMCP's public site, or `nil` for a host that isn't a plain name.
    static func origin(forHost host: String?) -> String? {
        guard let host = host?.trimmingCharacters(in: .whitespaces).lowercased(), !host.isEmpty,
            host.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }),
            let components = URLComponents(string: "https://\(host)"), components.host == host
        else { return nil }
        return "https://\(host)"
    }

    private static let cachedMainBundleIconDataURI: String? = loadBundledIconDataURI(bundle: .main)
    private static let serverInfoMarker = Data("\"serverInfo\"".utf8)

    /// The bundled 192px icon as a `data:image/png;base64,...` URI for clients without an HTTPS host
    /// (such as local stdio or plain-HTTP tailnet sessions).
    static func bundledIconDataURI(bundle: Bundle = .main) -> String? {
        if bundle === Bundle.main { return cachedMainBundleIconDataURI }
        return loadBundledIconDataURI(bundle: bundle)
    }

    private static func loadBundledIconDataURI(bundle: Bundle) -> String? {
        guard let url = bundle.url(forResource: "imcp-icon-192", withExtension: "png"),
            let data = try? Data(contentsOf: url)
        else { return nil }
        return "data:image/png;base64,\(data.base64EncodedString())"
    }

    /// The identity fields for `serverInfo`.
    static func fields(origin: String?, fallbackIconDataURI: String? = nil) -> [String: Any] {
        var fields: [String: Any] = ["title": title]
        if let origin {
            fields["websiteUrl"] = origin
            fields["icons"] = iconPaths.map { icon -> [String: Any] in
                [
                    "src": origin + icon.path,
                    "mimeType": "image/png",
                    "sizes": ["\(icon.size)x\(icon.size)"],
                ]
            }
        } else if let fallbackIconDataURI {
            fields["icons"] = [
                [
                    "src": fallbackIconDataURI,
                    "mimeType": "image/png",
                    "sizes": ["192x192"],
                ]
            ]
        }
        return fields
    }

    /// `data` with the identity added to `result.serverInfo` if it is a response to `initialize`,
    /// and otherwise `data` unchanged. Fields that the server already set stay.
    static func decorate(_ data: Data, origin: String?, fallbackIconDataURI: String? = nil) -> Data {
        // Every message passes through, so skip the parse for all but the initialize result.
        guard data.range(of: serverInfoMarker) != nil,
            var message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            var result = message["result"] as? [String: Any],
            var info = result["serverInfo"] as? [String: Any]
        else { return data }
        for (key, value) in fields(origin: origin, fallbackIconDataURI: fallbackIconDataURI) where info[key] == nil {
            info[key] = value
        }
        result["serverInfo"] = info
        message["result"] = result
        return (try? JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes])) ?? data
    }
}

/// Passes everything to `base`, except that it adds iMCP's identity to the `initialize` result.
actor IdentityTransport: Transport {
    nonisolated let logger: Logger
    private let base: any Transport
    private let origin: String?
    private let fallbackIconDataURI: String?

    init(_ base: any Transport, origin: String?, fallbackIconDataURI: String? = nil) {
        self.base = base
        self.origin = origin
        self.fallbackIconDataURI = fallbackIconDataURI
        self.logger = Logger(label: "me.mattt.iMCP.identity-transport")
    }

    func connect() async throws { try await base.connect() }

    func disconnect() async { await base.disconnect() }

    func send(_ data: Data) async throws {
        try await base.send(ServerIdentity.decorate(data, origin: origin, fallbackIconDataURI: fallbackIconDataURI))
    }

    func receive() -> AsyncThrowingStream<Data, Swift.Error> {
        // `receive()` on an actor transport is isolated to it, so ask it through a stream of our own.
        let base = base
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await message in await base.receive() { continuation.yield(message) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
