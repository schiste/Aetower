import Foundation
import SwiftUI

/// Marks a view as a consumer of the full SystemSnapshot decode. While at
/// least one such view is on screen, AppState fetches the full snapshot every
/// tick; otherwise the expensive FFI decode drops to the evaluator floor
/// cadence. Attach to the outermost content of every view that reads
/// entitiesState/timelineState/hostState-derived detail.
private struct FullSnapshotDemandModifier: ViewModifier {
    let state: AppState
    let reason: String
    let isDemanded: Bool
    @State private var token: UUID?

    func body(content: Content) -> some View {
        content
            .onAppear {
                reconcileDemand(isDemanded)
            }
            .onChange(of: isDemanded) { _, newValue in
                reconcileDemand(newValue)
            }
            .onDisappear {
                reconcileDemand(false)
            }
    }

    private func reconcileDemand(_ demanded: Bool) {
        if demanded, token == nil {
            token = state.beginFullSnapshotDemand(reason: reason)
        } else if !demanded, let token {
            state.endFullSnapshotDemand(token)
            self.token = nil
        }
    }
}

extension View {
    public func demandsFullSnapshot(from state: AppState, reason: String = "unspecified") -> some View {
        demandsFullSnapshot(from: state, when: true, reason: reason)
    }

    public func demandsFullSnapshot(
        from state: AppState,
        when isDemanded: Bool,
        reason: String = "unspecified"
    ) -> some View {
        modifier(FullSnapshotDemandModifier(state: state, reason: reason, isDemanded: isDemanded))
    }
}
