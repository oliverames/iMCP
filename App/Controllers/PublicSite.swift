import Foundation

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
        <title>iMCP</title>
        <link rel="icon" href="/favicon.ico" sizes="any">
        <link rel="icon" type="image/png" sizes="192x192" href="/icon-192.png">
        <link rel="icon" type="image/png" sizes="512x512" href="/icon-512.png">
        <link rel="apple-touch-icon" href="/apple-touch-icon.png">
        </head>
        <body><p>iMCP</p></body>
        </html>
        """
}
