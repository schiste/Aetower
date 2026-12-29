extension RepositoryProjectModel {
    /// An editor can outlive a credential, a move or a newer status read.
    /// Only the current live model can supply cache data for the edited links.
    func applyingEdits(to current: [Self]) -> Self {
        var edited = withoutProviderStatus
        guard let live = current.first(where: { $0.id == id }),
              live.primaryRepoRoot == primaryRepoRoot, live.repoRemote == repoRemote else {
            return edited
        }
        if let link = githubRepositoryLink, live.githubRepositoryLink == link {
            edited.githubStatus = live.githubStatus
        }
        let retained = Set(cloudflareLinks.filter(live.cloudflareLinks.contains).map(\.identityKey))
        edited.cloudflareStatuses = live.cloudflareStatuses?.filter { retained.contains($0.linkIdentityKey) }
        return edited
    }

    mutating func removeStatus(for provider: ProjectProvider, link: RepositoryProjectLinkModel? = nil) {
        switch provider {
        case .github:
            githubStatus = nil
        case .cloudflare:
            if let link {
                cloudflareStatuses?.removeAll { $0.linkIdentityKey == link.identityKey }
            } else {
                cloudflareStatuses = nil
            }
        }
    }
}
