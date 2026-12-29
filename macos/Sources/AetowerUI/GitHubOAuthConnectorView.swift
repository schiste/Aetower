import AppKit
import SwiftUI

struct GitHubOAuthConnectorView: View {
    @Binding private var clientID: String
    @Binding private var scopesText: String

    private let showsConfigurationFields: Bool
    private let showsHelpText: Bool
    private let showsDisconnectButton: Bool
    private let onConfigurationApplied: (String, String) -> Void
    private let onCredentialChanged: () -> Void

    @State private var credentialSource: ProviderCredentialSource = .none
    @State private var phase: OAuthConnectorPhase = .idle
    @State private var oauthTask: Task<Void, Never>?

    init(
        clientID: Binding<String>,
        scopesText: Binding<String>,
        showsConfigurationFields: Bool = true,
        showsHelpText: Bool = true,
        showsDisconnectButton: Bool = true,
        onConfigurationApplied: @escaping (String, String) -> Void = { _, _ in },
        onCredentialChanged: @escaping () -> Void = {}
    ) {
        self._clientID = clientID
        self._scopesText = scopesText
        self.showsConfigurationFields = showsConfigurationFields
        self.showsHelpText = showsHelpText
        self.showsDisconnectButton = showsDisconnectButton
        self.onConfigurationApplied = onConfigurationApplied
        self.onCredentialChanged = onCredentialChanged
    }

    var body: some View {
        VStack(alignment: .leading, spacing: AetowerDesign.Spacing.xs) {
            if showsConfigurationFields {
                TextField("OAuth client ID", text: $clientID)
                    .textFieldStyle(.roundedBorder)
                    .aetowerUtilityTextInput()
                TextField("OAuth scopes", text: $scopesText)
                    .textFieldStyle(.roundedBorder)
                    .aetowerUtilityTextInput()
            }

            HStack(spacing: AetowerDesign.Spacing.sm) {
                Button {
                    connect()
                } label: {
                    Label("Connect GitHub", systemImage: "person.crop.circle.badge.checkmark")
                }
                .disabled(phase.isBusy)

                if phase.isBusy {
                    ProgressView()
                        .controlSize(.small)
                }

                if showsDisconnectButton && credentialSource == .oauth {
                    Button("Disconnect OAuth", systemImage: "xmark.circle", action: disconnect)
                }
            }
            .controlSize(.small)

            if case .working(_, .waiting(let userCode, let verificationURI, _)) = phase {
                HStack(spacing: AetowerDesign.Spacing.sm) {
                    Text(userCode)
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(AetowerDesign.Ink.primary)
                    Button {
                        copyUserCode(userCode)
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                    }
                    Button {
                        NSWorkspace.shared.open(verificationURI)
                    } label: {
                        Label("Open", systemImage: "safari")
                    }
                }
                .controlSize(.small)
                Text("Enter the code at \(verificationURI.absoluteString).")
                    .font(AetowerDesign.Typography.metadata)
                    .foregroundStyle(AetowerDesign.Ink.secondary)
            }

            if let statusMessage = phase.message {
                Text(statusMessage)
                    .font(AetowerDesign.Typography.metadata)
                    .foregroundStyle(AetowerDesign.Ink.secondary)
            }

            if showsHelpText {
                Text(
                    "OAuth client ID is public. Leave scopes blank for public data, or request broader scopes only when needed."
                )
                .font(AetowerDesign.Typography.metadata)
                .foregroundStyle(AetowerDesign.Ink.secondary)
            }
        }
        .onAppear(perform: reloadCredentialSource)
        .onDisappear {
            phase.cancel()
            oauthTask?.cancel()
            oauthTask = nil
        }
    }

    private var normalizedClientID: String {
        clientID.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var normalizedScopesText: String {
        SettingsStore.normalizedOAuthScopes(scopesText)
    }

    private func connect() {
        guard !phase.isBusy else { return }
        let appliedClientID = normalizedClientID
        let appliedScopesText = normalizedScopesText
        let requestedScopes = appliedScopesText.split(whereSeparator: \.isWhitespace).map(String.init)
        clientID = appliedClientID
        scopesText = appliedScopesText

        guard !appliedClientID.isEmpty else {
            phase.validationFailed("Set a GitHub OAuth client ID first.")
            return
        }

        guard let attempt = phase.begin(.requestDeviceCode) else { return }
        onConfigurationApplied(appliedClientID, appliedScopesText)
        let client = GitHubOAuthDeviceClient.live

        oauthTask = Task { @MainActor in
            guard phase.owns(attempt) else { return }
            do {
                let deviceCode = try await client.requestDeviceCode(
                    clientID: appliedClientID,
                    scopes: requestedScopes
                )
                try Task.checkCancellation()
                guard try phase.receive(.deviceCode(deviceCode.userCode, deviceCode.verificationURI), for: attempt)
                else { return }
                NSWorkspace.shared.open(deviceCode.verificationURI)
                try await poll(
                    client: client,
                    clientID: appliedClientID,
                    deviceCode: deviceCode,
                    attempt: attempt
                )
            } catch is CancellationError {
                guard phase.owns(attempt) else { return }
                phase.cancel()
                oauthTask = nil
            } catch {
                fail(error.localizedDescription, for: attempt)
            }
        }
    }

    private func fail(_ message: String, for attempt: UUID) {
        if phase.fail(message, for: attempt) {
            oauthTask = nil
        }
    }

    private func poll(
        client: GitHubOAuthDeviceClient,
        clientID: String,
        deviceCode: GitHubOAuthDeviceCode,
        attempt: UUID
    ) async throws {
        var interval = deviceCode.interval
        let expiresAt = Date().addingTimeInterval(TimeInterval(deviceCode.expiresIn))
        while Date() < expiresAt {
            let delay = try GitHubOAuthDeviceCode.delayNanoseconds(interval)
            try await Task.sleep(nanoseconds: delay)
            guard phase.owns(attempt) else { return }
            let result = try await client.pollAccessToken(
                clientID: clientID,
                deviceCode: deviceCode.deviceCode
            )
            try Task.checkCancellation()
            guard phase.owns(attempt) else { return }
            switch result {
            case .pending:
                try phase.receive(.polling(slowed: false), for: attempt)
            case let .slowDown(newInterval):
                interval = try GitHubOAuthDeviceCode.slowerInterval(current: interval, suggested: newInterval)
                try phase.receive(.polling(slowed: true), for: attempt)
            case let .authorized(token):
                try await store(token, client: client, attempt: attempt)
                return
            case let .denied(message), let .expired(message), let .failed(message):
                fail(message, for: attempt)
                return
            }
        }
        fail("GitHub device code expired.", for: attempt)
    }

    private func store(
        _ token: GitHubOAuthAccessToken,
        client: GitHubOAuthDeviceClient,
        attempt: UUID
    ) async throws {
        let identity = try? await client.fetchUserIdentity(accessToken: token.accessToken)
        try Task.checkCancellation()
        guard phase.owns(attempt) else { return }
        let credential = ProviderOAuthCredential(
            accessToken: token.accessToken,
            scopes: token.scopes,
            accountIdentity: identity,
            capturedAtMillis: ProviderOAuthCredential.currentMillis()
        )
        let stored = ProviderCredentialStore().storeOAuthCredential(credential, for: .github)
        guard stored else {
            fail("Could not store GitHub OAuth token in Keychain.", for: attempt)
            return
        }
        let message = identity.map { "Connected to GitHub as \($0)." }
            ?? "Connected to GitHub."
        try phase.receive(.success(message), for: attempt)
        oauthTask = nil
        reloadCredentialSource()
        onCredentialChanged()
    }

    private func disconnect() {
        guard let attempt = phase.begin(.disconnect(provider: "GitHub")) else { return }
        oauthTask?.cancel()
        oauthTask = nil
        do {
            _ = try ProviderCredentialStore().removeOAuthCredential(for: .github)
        } catch {
            fail("Could not remove GitHub OAuth credentials. Check Keychain access and retry.", for: attempt)
            return
        }
        do {
            try phase.receive(.success("GitHub OAuth disconnected."), for: attempt)
        } catch {
            phase.fail(error.localizedDescription, for: attempt)
        }
        reloadCredentialSource()
        onCredentialChanged()
    }

    private func reloadCredentialSource() {
        credentialSource = ProviderCredentialStore().credentialSource(for: .github)
    }

    private func copyUserCode(_ userCode: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(userCode, forType: .string)
    }
}
