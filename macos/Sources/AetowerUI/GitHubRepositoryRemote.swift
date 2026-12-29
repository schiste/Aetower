import Foundation

/// Infer links only for the public GitHub host. A stored explicit link is
/// independent of this discovery rule and takes priority in the project view.
enum GitHubRepositoryRemote {
    static func link(
        remote: String,
        host: String? = nil,
        owner: String? = nil,
        name: String? = nil
    ) -> RepositoryProjectLinkModel? {
        let knownHost = host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        guard knownHost.isEmpty || knownHost == "github.com" else { return nil }

        let source = remote.trimmingCharacters(in: .whitespacesAndNewlines)
        if source.isEmpty {
            guard knownHost == "github.com", let owner, let name,
                  validSegment(owner), validSegment(name) else { return nil }
            return .githubRepository(owner: owner, repo: name)
        }

        guard let path = path(for: source) else { return nil }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let account = String(parts[0])
        let repo = parts[1].hasSuffix(".git") ? String(parts[1].dropLast(4)) : String(parts[1])
        guard validSegment(account), validSegment(repo) else { return nil }
        // Inventory keys are lowercased. Preserve their spelling when they
        // match, but do not combine details from two different remotes.
        let user = owner.flatMap { $0.isEmpty ? nil : $0 } ?? account
        let project = name.flatMap { $0.isEmpty ? nil : $0 } ?? repo
        guard user.lowercased() == account.lowercased(), project.lowercased() == repo.lowercased() else {
            return nil
        }
        return .githubRepository(owner: user, repo: project)
    }

    private static func path(for source: String) -> String? {
        let path: String
        if source.contains("://") {
            guard let url = URLComponents(string: source),
                  let scheme = url.scheme?.lowercased(),
                  ["http", "https", "ssh", "git"].contains(scheme),
                  url.host?.lowercased() == "github.com",
                  url.percentEncodedPath.hasPrefix("/") else { return nil }
            path = String(url.percentEncodedPath.dropFirst())
        } else {
            // Includes the redacted SCP form and normalized git_remote_key.
            let lower = source.lowercased()
            guard let prefix = ["git@github.com:", "github.com:", "github.com/"].first(where: lower.hasPrefix)
            else { return nil }
            path = String(source.dropFirst(prefix.count))
        }
        return path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    private static func validSegment(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".." && value.utf8.allSatisfy {
            switch $0 {
            case 48...57, 65...90, 97...122, 45, 46, 95: true
            default: false
            }
        }
    }
}
