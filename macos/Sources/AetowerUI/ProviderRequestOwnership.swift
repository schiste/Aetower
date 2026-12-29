import Foundation

/// A read can be superseded immediately. A submitted POST must keep its
/// reservation until the server replies, even if its UI no longer exists.
@MainActor
final class ProviderRequestOwnership {
    enum ReadKey: Hashable {
        case github(String)
        case cloudflare(String)
    }

    fileprivate enum Action: Hashable, Sendable {
        case rerun(owner: String, repo: String, run: String)
        case redeploy(account: String, project: String, deployment: String)
    }

    struct Ticket: Sendable {
        let id = UUID().uuidString
        let root: String
        let link: RepositoryProjectLinkModel
        private let projectID: String
        private let revision: UUID

        @MainActor
        fileprivate init(project: RepositoryProjectModel, link: RepositoryProjectLinkModel) {
            root = project.primaryRepoRoot
            projectID = project.id
            self.link = link
            revision = Self.authority(link).revision
        }

        @MainActor
        private static func authority(_ link: RepositoryProjectLinkModel) -> ProviderCredentialAuthority {
            switch link.provider {
            case .github: .github
            case .cloudflare: .cloudflare
            }
        }

        @MainActor
        func matches(_ project: RepositoryProjectModel?) -> Bool {
            guard let project, project.id == projectID, project.primaryRepoRoot == root,
                  Self.authority(link).revision == revision else { return false }
            switch link.provider {
            case .github: return project.githubRepositoryLink == link
            case .cloudflare: return project.cloudflareLinks.contains(link)
            }
        }
    }

    struct Mutation: Sendable {
        fileprivate let action: Action
        fileprivate let ticket: Ticket
    }

    private var reads: [ReadKey: Ticket] = [:]
    private var pending: [Action: Ticket] = [:]
    private var obsolete: Set<String> = []

    func beginRead(_ key: ReadKey, project: RepositoryProjectModel, link: RepositoryProjectLinkModel) -> String {
        let ticket = Ticket(project: project, link: link)
        reads[key] = ticket
        return ticket.id
    }

    func takeRead(_ key: ReadKey, id: String) -> Ticket? {
        guard reads[key]?.id == id else { return nil }
        return reads.removeValue(forKey: key)
    }

    func reserve(project: RepositoryProjectModel, link: RepositoryProjectLinkModel, actionID: String) -> Mutation? {
        let ticket = Ticket(project: project, link: link)
        guard ticket.matches(project) else { return nil }
        // Scope by remote resource, not by window, local path, branch or account token.
        let action: Action
        switch link.provider {
        case .github:
            guard let owner = link.owner, let repo = link.repo else { return nil }
            action = .rerun(owner: owner.lowercased(), repo: repo.lowercased(), run: actionID)
        case .cloudflare:
            guard link.kind == .pages, let account = link.accountId, let name = link.projectName else { return nil }
            action = .redeploy(account: account, project: name, deployment: actionID)
        }
        guard pending[action] == nil else { return nil }
        for earlier in pending.values where earlier.root == ticket.root && earlier.link == link {
            obsolete.insert(earlier.id)
        }
        pending[action] = ticket
        return Mutation(action: action, ticket: ticket)
    }

    func finish(_ mutation: Mutation, current: RepositoryProjectModel?) -> Bool {
        guard pending[mutation.action]?.id == mutation.ticket.id else { return false }
        pending[mutation.action] = nil
        return obsolete.remove(mutation.ticket.id) == nil && mutation.ticket.matches(current)
    }

    /// Retire old owners at each edit so switching back to a previous link
    /// cannot re-enable its in-flight results.
    func invalidateObsolete(in projects: [RepositoryProjectModel]) -> [ReadKey] {
        func current(_ ticket: Ticket) -> RepositoryProjectModel? {
            RepositoryProjectStore.project(forRepoRoot: ticket.root, in: projects)
        }
        for ticket in pending.values where !ticket.matches(current(ticket)) {
            obsolete.insert(ticket.id)
        }
        let removed = reads.compactMap { key, ticket in ticket.matches(current(ticket)) ? nil : key }
        for key in removed { reads[key] = nil }
        return removed
    }

    func stop() {
        reads.removeAll()
        obsolete.formUnion(pending.values.map(\.id))
    }
}
