import AetowerBridge
import AppKit
import SwiftUI

enum MonitorAgentIcon: String, Sendable {
    case chatgpt
    case claude

    init?(kind: EntityKind, name: String) {
        guard kind == .aiAgent else { return nil }
        switch name {
        case "Codex": self = .chatgpt
        case "Claude Code": self = .claude
        default: return nil
        }
    }

    var applicationIDs: [String] {
        switch self {
        case .chatgpt: return ["com.openai.chat", "com.openai.codex"]
        case .claude: return ["com.anthropic.claudefordesktop", "com.anthropic.claude"]
        }
    }
}

struct MonitorIconSource: Equatable, Sendable {
    let path: String?
    let bundleID: String?
    let pid: UInt32?
    var agent: MonitorAgentIcon? = nil

    // A helper inside a nested bundle belongs to the outer application.
    var applicationPath: String? {
        guard let path, path.hasPrefix("/") else { return nil }
        var parts = [Substring]()
        for part in path.split(separator: "/") {
            guard part != ".." else { return nil }
            parts.append(part)
            if part.lowercased().hasSuffix(".app") {
                return "/" + parts.joined(separator: "/")
            }
        }
        return nil
    }

    func matches(executable: String?, identifier: String?) -> Bool {
        if let registeredID { return identifier == registeredID }
        return path == nil || path == executable
    }

    var registeredID: String? {
        // The identity engine manufactures local.<slug> for path-based groups.
        guard let bundleID, !bundleID.hasPrefix("local."), bundleID.contains(".") else { return nil }
        return bundleID
    }
}

// Serialize Launch Services lookups away from scrolling and live sample updates.
actor MonitorIconStore {
    static let shared = MonitorIconStore()
    private let images = NSCache<NSString, CGImage>()

    init() {
        images.countLimit = 192
    }

    func image(for source: MonitorIconSource) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        if let agent = source.agent, let image = providerIcon(agent) { return image }
        if let path = source.applicationPath, let icon = icon(at: path) { return icon }
        if let pid = source.pid, pid > 0, let id = pid_t(exactly: pid),
           let app = NSRunningApplication(processIdentifier: id),
           let url = app.bundleURL, url.isFileURL,
           source.matches(executable: app.executableURL?.path, identifier: app.bundleIdentifier),
           let icon = icon(at: url.path) {
            return icon
        }
        return source.registeredID.flatMap { registeredIcon($0) }
    }

    private func providerIcon(_ agent: MonitorAgentIcon) -> CGImage? {
        let key = agent.rawValue as NSString
        if let cached = images.object(forKey: key) { return cached }
        for identifier in agent.applicationIDs {
            if let image = registeredIcon(identifier) {
                images.setObject(image, forKey: key)
                return image
            }
        }
        // Optional per-user logo for CLI-only installations.
        let url = URL.applicationSupportDirectory
            .appending(path: "Aetower/Icons/\(agent.rawValue).png")
        guard let local = NSImage(contentsOf: url) else { return nil }
        return cache(local, key: key)
    }

    private func registeredIcon(_ identifier: String) -> CGImage? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier),
              url.isFileURL else { return nil }
        return icon(at: url.path)
    }

    private func icon(at path: String) -> CGImage? {
        if let image = images.object(forKey: path as NSString) { return image }
        guard path.lowercased().hasSuffix(".app"),
              Bundle(path: path)?.executableURL != nil else { return nil }
        return cache(NSWorkspace.shared.icon(forFile: path), key: path as NSString)
    }

    private func cache(_ icon: NSImage, key: NSString) -> CGImage? {
        var rect = CGRect(x: 0, y: 0, width: 64, height: 64)
        guard let image = icon.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return nil }
        images.setObject(image, forKey: key)
        return image
    }
}

struct MonitorProcessIcon: View {
    let kind: EntityKind
    let source: MonitorIconSource
    let size: CGFloat
    @State private var resolved: (source: MonitorIconSource, image: CGImage)?

    init(kind: EntityKind, source: MonitorIconSource, size: CGFloat = MonitorColumnLayout.leadingAccessoryWidth) {
        self.kind = kind
        self.source = source
        self.size = size
    }

    init(entity: EntitySnapshot, size: CGFloat = MonitorColumnLayout.leadingAccessoryWidth) {
        self.init(
            kind: entity.entityKind,
            source: MonitorIconSource(
                path: entity.executablePath, bundleID: entity.bundleId,
                pid: entity.components.first?.processId ?? entity.processLineage.first?.pid,
                agent: MonitorAgentIcon(kind: entity.entityKind, name: entity.displayName)
            ),
            size: size
        )
    }

    var body: some View {
        Group {
            if let resolved, resolved.source == source {
                Image(decorative: resolved.image, scale: 2)
                    .renderingMode(.original)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
            } else {
                Image(systemName: fallback.symbol)
                    .font(AetowerDesign.Typography.metricValue(size: size * 0.7, weight: .medium))
                    .foregroundStyle(fallback.tint)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
        .task(id: source) {
            let image = await MonitorIconStore.shared.image(for: source)
            guard !Task.isCancelled else { return }
            resolved = image.map { (source, $0) }
        }
    }

    private var fallback: (symbol: String, tint: Color) {
        typealias Tint = AetowerDesign.ProcessIcon
        switch kind {
        case .app: return ("app.fill", Tint.application)
        case .browser: return ("globe", Tint.browser)
        case .daemon: return ("gearshape.2.fill", Tint.daemon)
        case .terminalSession: return ("terminal.fill", Tint.terminal)
        case .aiAgent: return ("cpu.fill", Tint.agent)
        case .service: return ("server.rack", Tint.service)
        case .unknown: return ("questionmark.circle", AetowerDesign.Ink.secondary)
        }
    }
}
