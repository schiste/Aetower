import AppKit
import Foundation

struct BrowserAttributionEndpointSummary: Equatable, Sendable {
    let endpoint: String
    let pageTargetCount: Int
    let totalTargetCount: Int

    var exposesPageTargets: Bool {
        pageTargetCount > 0
    }
}

enum BrowserAttributionSetupError: Error, LocalizedError, Equatable, Sendable {
    case chromeNotFound
    case invalidEndpoint(String)
    case invalidResponse(String)
    case launchFailed(String)
    case endpointUnavailable(String)
    case endpointDidNotBecomeReady(String)

    var errorDescription: String? {
        switch self {
        case .chromeNotFound:
            return "Google Chrome was not found in Applications."
        case .invalidEndpoint(let endpoint):
            return "Use a full http:// or https:// browser debug endpoint. Current value: \(endpoint)"
        case .invalidResponse(let detail):
            return "The endpoint responded, but it did not look like Chromium debug JSON. \(detail)"
        case .launchFailed(let detail):
            return "Chrome could not be opened. \(detail)"
        case .endpointUnavailable(let detail):
            return "The browser debug endpoint is not reachable. \(detail)"
        case .endpointDidNotBecomeReady(let detail):
            return "Chrome opened, but the debug endpoint did not become ready. \(detail)"
        }
    }
}

enum BrowserAttributionSetup {
    static let defaultPort = 9222
    static let defaultEndpoint = "http://127.0.0.1:\(defaultPort)/json/list"
    private static let requestTimeoutSeconds = 2.0
    private static let launchReadinessTimeoutNanoseconds: UInt64 = 6_000_000_000
    private static let launchReadinessPollNanoseconds: UInt64 = 350_000_000

    static var dedicatedProfileDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first ?? FileManager.default.homeDirectoryForCurrentUser
        return base
            .appendingPathComponent("Aetower", isDirectory: true)
            .appendingPathComponent("BrowserProfiles", isDirectory: true)
            .appendingPathComponent("ChromeDebug", isDirectory: true)
    }

    static var dedicatedProfileDisplayPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let path = dedicatedProfileDirectory.path
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    static func launchArguments(profileDirectory: URL = dedicatedProfileDirectory) -> [String] {
        [
            "--remote-debugging-port=\(defaultPort)",
            "--user-data-dir=\(profileDirectory.path)",
            "--no-first-run",
            "--new-window",
            welcomePageURL(profileDirectory: profileDirectory).absoluteString,
        ]
    }

    static func welcomePageURL(profileDirectory: URL = dedicatedProfileDirectory) -> URL {
        profileDirectory.appendingPathComponent("Aetower Browser Attribution.html")
    }

    @MainActor
    static func enableDedicatedChrome() async throws -> BrowserAttributionEndpointSummary {
        do {
            _ = try await probeEndpoint(defaultEndpoint)
        } catch BrowserAttributionSetupError.endpointUnavailable {
            // Expected when the dedicated browser has not been launched yet.
        } catch BrowserAttributionSetupError.invalidResponse(let detail) {
            throw BrowserAttributionSetupError.invalidResponse(
                "Port \(defaultPort) is already in use, but it is not exposing /json/list. \(detail)"
            )
        } catch {
            throw error
        }

        try Task.checkCancellation()
        let executableURL = try chromeExecutableURL()
        do {
            try prepareDedicatedProfile()
        } catch {
            throw BrowserAttributionSetupError.launchFailed(
                "Could not prepare \(dedicatedProfileDisplayPath): \(error.localizedDescription)"
            )
        }

        try Task.checkCancellation()
        let process = Process()
        process.executableURL = executableURL
        process.arguments = launchArguments()
        do {
            try process.run()
        } catch {
            throw BrowserAttributionSetupError.launchFailed(error.localizedDescription)
        }

        return try await waitForEndpoint(defaultEndpoint)
    }

    static func probeEndpoint(_ endpoint: String) async throws -> BrowserAttributionEndpointSummary {
        try Task.checkCancellation()
        guard let url = URL(string: endpoint),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw BrowserAttributionSetupError.invalidEndpoint(endpoint)
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = requestTimeoutSeconds
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            try Task.checkCancellation()
            if let httpResponse = response as? HTTPURLResponse,
               !(200..<300).contains(httpResponse.statusCode) {
                throw BrowserAttributionSetupError.invalidResponse(
                    "HTTP \(httpResponse.statusCode) from \(endpoint)."
                )
            }
            return try parseTargetSummary(from: data, endpoint: endpoint)
        } catch let setupError as BrowserAttributionSetupError {
            throw setupError
        } catch {
            try Task.checkCancellation()
            throw BrowserAttributionSetupError.endpointUnavailable(error.localizedDescription)
        }
    }

    static func parseTargetSummary(
        from data: Data,
        endpoint: String
    ) throws -> BrowserAttributionEndpointSummary {
        do {
            let targets = try JSONDecoder().decode([ChromiumDebugTarget].self, from: data)
            let pageCount = targets.filter { $0.targetType == "page" }.count
            return BrowserAttributionEndpointSummary(
                endpoint: endpoint,
                pageTargetCount: pageCount,
                totalTargetCount: targets.count
            )
        } catch {
            throw BrowserAttributionSetupError.invalidResponse(error.localizedDescription)
        }
    }

    @MainActor
    private static func chromeExecutableURL() throws -> URL {
        let bundleCandidates = [
            "com.google.Chrome",
            "com.google.Chrome.beta",
            "com.google.Chrome.dev",
            "com.google.Chrome.canary",
        ]
        for bundleID in bundleCandidates {
            if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID),
               let executableURL = executableURL(in: appURL) {
                return executableURL
            }
        }

        let fallbackAppPaths = [
            "/Applications/Google Chrome.app",
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Applications/Google Chrome.app")
                .path,
        ]
        for path in fallbackAppPaths {
            if let executableURL = executableURL(in: URL(fileURLWithPath: path)) {
                return executableURL
            }
        }
        throw BrowserAttributionSetupError.chromeNotFound
    }

    private static func executableURL(in appURL: URL) -> URL? {
        let candidates = [
            "Google Chrome",
            "Google Chrome Beta",
            "Google Chrome Dev",
            "Google Chrome Canary",
        ]
        for name in candidates {
            let url = appURL
                .appendingPathComponent("Contents", isDirectory: true)
                .appendingPathComponent("MacOS", isDirectory: true)
                .appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: url.path) {
                return url
            }
        }
        return nil
    }

    static func waitForEndpoint(
        _ endpoint: String,
        probe: @Sendable (String) async throws -> BrowserAttributionEndpointSummary = probeEndpoint
    ) async throws -> BrowserAttributionEndpointSummary {
        let started = DispatchTime.now().uptimeNanoseconds
        var lastError: Error?
        while DispatchTime.now().uptimeNanoseconds - started < launchReadinessTimeoutNanoseconds {
            try await Task.sleep(nanoseconds: launchReadinessPollNanoseconds)
            try Task.checkCancellation()
            do {
                let result = try await probe(endpoint)
                try Task.checkCancellation()
                return result
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                lastError = error
            }
        }
        throw BrowserAttributionSetupError.endpointDidNotBecomeReady(
            lastError?.localizedDescription ?? "Timed out waiting for \(endpoint)."
        )
    }

    private static func prepareDedicatedProfile() throws {
        try FileManager.default.createDirectory(
            at: dedicatedProfileDirectory,
            withIntermediateDirectories: true
        )
        try welcomePageHTML.write(
            to: welcomePageURL(),
            atomically: true,
            encoding: .utf8
        )
    }

    private static let welcomePageHTML = """
    <!doctype html>
    <html lang="en">
    <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <title>Aetower Browser Attribution</title>
      <style>
        :root {
          color-scheme: light dark;
          font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Segoe UI", sans-serif;
          background: Canvas;
          color: CanvasText;
        }
        body {
          margin: 0;
          min-height: 100vh;
          display: grid;
          place-items: center;
        }
        main {
          width: min(680px, calc(100vw - 48px));
        }
        h1 {
          margin: 0 0 12px;
          font-size: 28px;
          line-height: 1.15;
        }
        p {
          margin: 0 0 14px;
          color: color-mix(in srgb, CanvasText 72%, transparent);
          font-size: 15px;
          line-height: 1.5;
        }
        .badge {
          display: inline-flex;
          align-items: center;
          gap: 8px;
          margin-bottom: 18px;
          padding: 6px 10px;
          background: color-mix(in srgb, #0a84ff 14%, Canvas);
          color: #0a84ff;
          font-size: 13px;
          font-weight: 650;
        }
        code {
          font-family: "SF Mono", ui-monospace, monospace;
          font-size: 13px;
        }
      </style>
    </head>
    <body>
      <main>
        <div class="badge">Dedicated Aetower browser profile</div>
        <h1>Browser attribution is ready.</h1>
        <p>
          Use this Chrome window when you want Aetower to attribute browser load to individual tabs.
          Your normal Chrome profile is not exposed to the debug endpoint.
        </p>
        <p>
          Open the pages you want to inspect in this window. Aetower will read local tab metadata from
          <code>127.0.0.1:9222</code> and show tab context in Monitor.
        </p>
      </main>
    </body>
    </html>
    """
}

private struct ChromiumDebugTarget: Decodable {
    let targetType: String?

    private enum CodingKeys: String, CodingKey {
        case targetType = "type"
    }
}
