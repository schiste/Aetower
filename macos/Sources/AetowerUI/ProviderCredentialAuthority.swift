import Foundation
import Observation

/// Shared by the Settings and Projects windows. An authorization can be
/// superseded without changing the credentials used for existing requests.
@MainActor
@Observable
final class ProviderCredentialAuthority {
    static let github = ProviderCredentialAuthority()
    static let cloudflare = ProviderCredentialAuthority()
    static let binaryReputation = ProviderCredentialAuthority()

    private(set) var revision = UUID()
    @ObservationIgnored private var owner: UUID?
    @ObservationIgnored private var cancelOwner: (() -> Void)?

    func claim(_ attempt: UUID, onSuperseded: @escaping () -> Void) {
        let previous = cancelOwner
        owner = attempt
        cancelOwner = onSuperseded
        previous?()
    }

    func owns(_ attempt: UUID) -> Bool {
        owner == attempt
    }

    func release(_ attempt: UUID) {
        guard owns(attempt) else { return }
        owner = nil
        cancelOwner = nil
    }

    /// Call immediately before a synchronous credential write. Even failed
    /// multi-item writes can change the underlying Keychain.
    func recordMutation(_ attempt: UUID) -> Bool {
        guard owns(attempt) else { return false }
        revision = UUID()
        return true
    }

    /// A manual edit or reset invalidates all older callbacks for this account.
    func invalidate() {
        let previous = cancelOwner
        owner = nil
        cancelOwner = nil
        revision = UUID()
        previous?()
    }
}
