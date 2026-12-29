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

    private struct Observer {
        weak var owner: AnyObject?
        let retire: @MainActor () -> Void
    }

    @ObservationIgnored private var observers: [Observer] = []
    @ObservationIgnored private var selection: ProviderCredentialSelection?
    @ObservationIgnored private var expiration: Task<Void, Never>?

    deinit { expiration?.cancel() }

    func observe<Owner: AnyObject>(_ owner: Owner, retire: @escaping @MainActor (Owner) -> Void) {
        observers.removeAll { $0.owner == nil || $0.owner === owner }
        observers.append(Observer(owner: owner) { [weak owner] in
            if let owner { retire(owner) }
        })
    }

    /// Only metadata is compared. Never retain the credential used by a request.
    /// The timer handles idle windows. Request and publication paths also check
    /// selection synchronously, including immediately after sleep or clock changes.
    func synchronize(_ current: ProviderCredentialSelection) {
        guard selection != current else { return }
        if selection != nil { rotate() }
        selection = current
        guard let deadline = current.expiresAtMillis else { return }
        expiration = Task { [weak self] in
            while !Task.isCancelled {
                let now = ProviderOAuthCredential.currentMillis()
                guard now < deadline else {
                    self?.rotate()
                    return
                }
                let delay = min(deadline - now, 60_000)
                do {
                    try await Task.sleep(for: .milliseconds(Int64(delay)))
                } catch {
                    return // Cancellation superseded this selection.
                }
            }
        }
    }

    private func rotate() {
        expiration?.cancel()
        expiration = nil
        selection = nil
        revision = UUID()
        observers.removeAll { $0.owner == nil }
        for observer in observers { observer.retire() }
    }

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
        rotate()
        return true
    }

    /// A manual edit or reset invalidates all older callbacks for this account.
    func invalidate() {
        let previous = cancelOwner
        owner = nil
        cancelOwner = nil
        rotate()
        previous?()
    }
}
