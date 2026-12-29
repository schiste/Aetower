import AppKit
import AuthenticationServices
import SwiftUI

struct CloudflareOAuthConnectorView: View {
    @Binding private var accountID: String
    @Binding private var clientID: String
    @Binding private var scopesText: String
    @Binding private var redirectURI: String

    private let showsConfigurationFields: Bool
    private let showsRegistrationButton: Bool
    private let showsHelpText: Bool
    private let showsDisconnectButton: Bool
    private let apiTokenProvider: () -> String?
    private let onConfigurationApplied: (String, String, String, String) -> Void
    private let onCredentialChanged: () -> Void

    @State private var credentialSource: ProviderCredentialSource = .none
    @State private var phase: OAuthConnectorPhase = .idle
    @State private var oauthTask: Task<Void, Never>?
    @State private var authSession: ASWebAuthenticationSession?
    @State private var presentationProvider = CloudflareOAuthPresentationProvider()
    @State private var displayedRevision: UUID?
    private let authority = ProviderCredentialAuthority.cloudflare

    init(
        accountID: Binding<String>,
        clientID: Binding<String>,
        scopesText: Binding<String>,
        redirectURI: Binding<String>,
        showsConfigurationFields: Bool = true,
        showsRegistrationButton: Bool = true,
        showsHelpText: Bool = true,
        showsDisconnectButton: Bool = true,
        apiTokenProvider: @escaping () -> String? = {
            ProviderCredentialStore().resolvedAccessToken(for: .cloudflare)
        },
        onConfigurationApplied: @escaping (String, String, String, String) -> Void = { _, _, _, _ in },
        onCredentialChanged: @escaping () -> Void = {}
    ) {
        self._accountID = accountID
        self._clientID = clientID
        self._scopesText = scopesText
        self._redirectURI = redirectURI
        self.showsConfigurationFields = showsConfigurationFields
        self.showsRegistrationButton = showsRegistrationButton
        self.showsHelpText = showsHelpText
        self.showsDisconnectButton = showsDisconnectButton
        self.apiTokenProvider = apiTokenProvider
        self.onConfigurationApplied = onConfigurationApplied
        self.onCredentialChanged = onCredentialChanged
    }

    var body: some View {
        VStack(alignment: .leading, spacing: AetowerDesign.Spacing.xs) {
            if showsConfigurationFields {
                TextField("Cloudflare account ID", text: $accountID)
                    .textFieldStyle(.roundedBorder)
                    .aetowerUtilityTextInput()
                TextField("OAuth client ID", text: $clientID)
                    .textFieldStyle(.roundedBorder)
                    .aetowerUtilityTextInput()
                TextField("OAuth scopes", text: $scopesText)
                    .textFieldStyle(.roundedBorder)
                    .aetowerUtilityTextInput()
                HStack(spacing: AetowerDesign.Spacing.xs) {
                    TextField("Redirect URI", text: $redirectURI)
                        .textFieldStyle(.roundedBorder)
                        .aetowerUtilityTextInput()
                    Button {
                        copyRedirectURI()
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                    }
                }
                .controlSize(.small)
            }

            HStack(spacing: AetowerDesign.Spacing.sm) {
                if showsRegistrationButton {
                    Button {
                        registerClient()
                    } label: {
                        Label("Register OAuth client", systemImage: "plus.circle")
                    }
                    .disabled(phase.isBusy)
                }

                Button {
                    connect()
                } label: {
                    Label("Connect Cloudflare", systemImage: "cloud")
                }
                .disabled(phase.isBusy)

                if phase.isBusy {
                    ProgressView()
                        .controlSize(.small)
                }

                if showsDisconnectButton && credentialSource == .oauth {
                    Button {
                        disconnect()
                    } label: {
                        Label("Disconnect OAuth", systemImage: "xmark.circle")
                    }
                    .disabled(phase.isDisconnecting)
                }
            }
            .controlSize(.small)

            if let statusMessage = phase.message {
                Text(statusMessage)
                    .font(AetowerDesign.Typography.metadata)
                    .foregroundStyle(AetowerDesign.Ink.secondary)
            }

            if showsHelpText {
                Text("Use a public Cloudflare OAuth client with PKCE and Pages/Workers read scopes.")
                    .font(AetowerDesign.Typography.metadata)
                    .foregroundStyle(AetowerDesign.Ink.secondary)
            }
        }
        .onChange(of: authority.revision, initial: true) { reloadCredentialSource() }
        .onDisappear {
            if case .working(let attempt, _) = phase { authority.release(attempt) }
            phase.cancel()
            cancelAuthorization()
        }
    }

    private func cancelAuthorization() {
        authSession?.cancel()
        authSession = nil
        oauthTask?.cancel()
        oauthTask = nil
    }

    private func fail(_ message: String, for attempt: UUID) {
        if authority.owns(attempt), phase.fail(message, for: attempt) {
            authority.release(attempt)
            oauthTask = nil
        }
    }

    private func begin(_ operation: OAuthConnectorPhase.Operation) -> UUID? {
        guard let attempt = phase.begin(operation) else { return nil }
        authority.claim(attempt) {
            guard phase.owns(attempt) else { return }
            phase.cancel()
            cancelAuthorization()
        }
        return attempt
    }

    private var normalizedAccountID: String {
        accountID.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var normalizedClientID: String {
        clientID.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var normalizedScopesText: String {
        SettingsStore.normalizedOAuthScopes(scopesText)
    }

    private var normalizedRedirectURI: String {
        SettingsStore.normalizedCloudflareOAuthRedirectURI(redirectURI)
    }

    private func connect() {
        guard !phase.isBusy else { return }
        let appliedClientID = normalizedClientID
        let appliedAccountID = normalizedAccountID
        let appliedScopesText = normalizedScopesText
        let requestedScopes = appliedScopesText.split(whereSeparator: \.isWhitespace).map(String.init)
        let appliedRedirectURI = normalizedRedirectURI
        accountID = appliedAccountID
        clientID = appliedClientID
        scopesText = appliedScopesText
        redirectURI = appliedRedirectURI

        guard !appliedClientID.isEmpty else {
            phase.validationFailed("Set a Cloudflare OAuth client ID first.")
            return
        }
        guard let callbackScheme = URL(string: appliedRedirectURI)?.scheme,
              !callbackScheme.isEmpty
        else {
            phase.validationFailed("Set a valid Cloudflare OAuth redirect URI first.")
            return
        }

        guard let attempt = begin(.openBrowser) else { return }
        onConfigurationApplied(
            appliedAccountID,
            appliedClientID,
            appliedScopesText,
            appliedRedirectURI
        )
        do {
            let pkce = try CloudflareOAuthPKCEGenerator.make()
            let client = CloudflareOAuthPKCEClient.live
            let authURL = try client.authorizationURL(
                clientID: appliedClientID,
                redirectURI: appliedRedirectURI,
                scopes: requestedScopes,
                state: pkce.state,
                codeChallenge: pkce.codeChallenge
            )
            startAuthenticationSession(
                url: authURL,
                callbackScheme: callbackScheme,
                clientID: appliedClientID,
                redirectURI: appliedRedirectURI,
                requestedScopes: requestedScopes,
                pkce: pkce,
                client: client,
                attempt: attempt
            )
        } catch {
            fail(error.localizedDescription, for: attempt)
        }
    }

    private func registerClient() {
        guard !phase.isBusy else { return }
        let appliedAccountID = normalizedAccountID
        let appliedScopesText = normalizedScopesText
        let requestedScopes = appliedScopesText.split(whereSeparator: \.isWhitespace).map(String.init)
        let appliedRedirectURI = normalizedRedirectURI
        accountID = appliedAccountID
        scopesText = appliedScopesText
        redirectURI = appliedRedirectURI

        guard !appliedAccountID.isEmpty else {
            phase.validationFailed("Set a Cloudflare account ID first.")
            return
        }
        guard URL(string: appliedRedirectURI)?.scheme?.isEmpty == false else {
            phase.validationFailed("Set a valid Cloudflare OAuth redirect URI first.")
            return
        }
        guard let apiToken = apiTokenProvider()?.trimmingCharacters(in: .whitespacesAndNewlines),
              !apiToken.isEmpty
        else {
            phase.validationFailed("Set a Cloudflare API token first.")
            return
        }

        guard let attempt = begin(.registerClient) else { return }
        oauthTask = Task { @MainActor in
            guard authority.owns(attempt) else { return }
            do {
                let registeredClientID = try await CloudflareOAuthPKCEClient.live
                    .registerOAuthClient(
                        accountID: appliedAccountID,
                        apiToken: apiToken,
                        redirectURI: appliedRedirectURI,
                        scopes: requestedScopes
                    )
                try Task.checkCancellation()
                guard authority.owns(attempt) else { return }
                guard try phase.receive(.success("Registered Cloudflare OAuth client."), for: attempt) else { return }
                authority.release(attempt)
                oauthTask = nil
                clientID = registeredClientID
                onConfigurationApplied(
                    appliedAccountID,
                    registeredClientID,
                    appliedScopesText,
                    appliedRedirectURI
                )
            } catch {
                fail(error.localizedDescription, for: attempt)
            }
        }
    }

    private func startAuthenticationSession(
        url: URL,
        callbackScheme: String,
        clientID: String,
        redirectURI: String,
        requestedScopes: [String],
        pkce: CloudflareOAuthPKCE,
        client: CloudflareOAuthPKCEClient,
        attempt: UUID
    ) {
        guard authority.owns(attempt) else { return }
        let session = ASWebAuthenticationSession(
            url: url,
            callbackURLScheme: callbackScheme
        ) { callbackURL, error in
            Task { @MainActor in
                guard authority.owns(attempt) else { return }
                guard case .working(let current, .starting(.openBrowser)) = phase, current == attempt else { return }
                authSession = nil
                if let error {
                    fail(error.localizedDescription, for: attempt)
                    return
                }
                guard let callbackURL else {
                    fail("Cloudflare OAuth returned no callback URL.", for: attempt)
                    return
                }
                handleCallback(
                    callbackURL,
                    clientID: clientID,
                    redirectURI: redirectURI,
                    requestedScopes: requestedScopes,
                    pkce: pkce,
                    client: client,
                    attempt: attempt
                )
            }
        }
        session.presentationContextProvider = presentationProvider
        session.prefersEphemeralWebBrowserSession = false
        authSession = session
        if !session.start(), authority.owns(attempt) {
            authSession = nil
            fail("Cloudflare OAuth browser session could not start.", for: attempt)
        }
    }

    private func handleCallback(
        _ callbackURL: URL,
        clientID: String,
        redirectURI: String,
        requestedScopes: [String],
        pkce: CloudflareOAuthPKCE,
        client: CloudflareOAuthPKCEClient,
        attempt: UUID
    ) {
        let callback = CloudflareOAuthPKCEClient.parseCallbackURL(callbackURL)
        guard callback.state == pkce.state else {
            fail("Cloudflare OAuth state did not match.", for: attempt)
            return
        }
        if let error = callback.error {
            fail(callback.errorDescription ?? "Cloudflare OAuth failed: \(error).", for: attempt)
            return
        }
        guard let code = callback.code, !code.isEmpty else {
            fail("Cloudflare OAuth returned no authorization code.", for: attempt)
            return
        }

        do {
            guard try phase.receive(.exchange, for: attempt) else { return }
        } catch {
            fail(error.localizedDescription, for: attempt)
            return
        }
        oauthTask = Task { @MainActor in
            guard authority.owns(attempt) else { return }
            do {
                let token = try await client.exchangeCode(
                    clientID: clientID,
                    code: code,
                    redirectURI: redirectURI,
                    codeVerifier: pkce.codeVerifier
                )
                try Task.checkCancellation()
                guard authority.owns(attempt) else { return }
                try await store(token, requestedScopes: requestedScopes, client: client, attempt: attempt)
            } catch {
                fail(error.localizedDescription, for: attempt)
            }
        }
    }

    private func store(
        _ token: CloudflareOAuthAccessToken,
        requestedScopes: [String],
        client: CloudflareOAuthPKCEClient,
        attempt: UUID
    ) async throws {
        let capturedAtMillis = ProviderOAuthCredential.currentMillis()
        let expiresAtMillis = try token.expiresAtMillis(capturedAtMillis: capturedAtMillis)
        let identity = try? await client.fetchUserIdentity(accessToken: token.accessToken)
        try Task.checkCancellation()
        guard phase.owns(attempt) else { return }
        let credential = ProviderOAuthCredential(
            accessToken: token.accessToken,
            refreshToken: token.refreshToken,
            expiresAtMillis: expiresAtMillis,
            scopes: token.scopes.isEmpty ? requestedScopes : token.scopes,
            accountIdentity: identity,
            capturedAtMillis: capturedAtMillis
        )
        guard authority.recordMutation(attempt) else { return }
        displayedRevision = authority.revision
        let stored = ProviderCredentialStore().storeOAuthCredential(credential, for: .cloudflare)
        guard stored else {
            fail("Could not store Cloudflare OAuth token in Keychain.", for: attempt)
            return
        }
        let message = identity.map { "Connected to Cloudflare as \($0)." }
            ?? "Connected to Cloudflare."
        try phase.receive(.success(message), for: attempt)
        authority.release(attempt)
        oauthTask = nil
        reloadCredentialSource()
        onCredentialChanged()
    }

    private func disconnect() {
        guard let attempt = begin(.disconnect(provider: "Cloudflare")) else { return }
        cancelAuthorization()
        let clientID = normalizedClientID
        let accessToken: String?
        guard authority.recordMutation(attempt) else { return }
        displayedRevision = authority.revision
        do {
            accessToken = try ProviderCredentialStore().removeOAuthCredential(for: .cloudflare)
        } catch {
            fail("Could not remove Cloudflare OAuth credentials. Check Keychain access and retry.", for: attempt)
            return
        }
        reloadCredentialSource()
        onCredentialChanged()

        // Revocation targets the captured token even if the connector disappears.
        // Never clear a replacement credential when this request completes.
        Task { @MainActor in
            do {
                if let accessToken, !accessToken.isEmpty, !clientID.isEmpty {
                    try await CloudflareOAuthPKCEClient.live.revoke(
                        accessToken: accessToken,
                        clientID: clientID
                    )
                }
                guard authority.owns(attempt) else { return }
                try phase.receive(.success("Cloudflare OAuth disconnected."), for: attempt)
                authority.release(attempt)
            } catch {
                fail("Cloudflare OAuth was removed locally. Remote revocation failed.", for: attempt)
            }
        }
    }

    private func reloadCredentialSource() {
        if displayedRevision != authority.revision, !phase.isBusy {
            phase = .idle
        }
        displayedRevision = authority.revision
        credentialSource = ProviderCredentialStore().credentialSource(for: .cloudflare)
    }

    private func copyRedirectURI() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(normalizedRedirectURI, forType: .string)
    }
}

private final class CloudflareOAuthPresentationProvider: NSObject,
    ASWebAuthenticationPresentationContextProviding
{
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        NSApplication.shared.keyWindow
            ?? NSApplication.shared.windows.first
            ?? NSWindow()
    }
}
