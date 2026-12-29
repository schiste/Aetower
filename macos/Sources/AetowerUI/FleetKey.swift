import Foundation
import Network
import Security

struct FleetKey {
    enum Failure: Error { case invalidCode, generation, unavailable, keychain }

    private static let account = "fleet.v2"
    // IANA TLS_PSK_WITH_AES_128_GCM_SHA256, as used by Network.framework PSK.
    private static let suite: UInt16 = 0x00A8
    private let bytes: Data
    var code: String { bytes.base64EncodedString() }

    init(code: String) throws {
        guard code.utf8.count == 44, let data = Data(base64Encoded: code),
              data.count == 32, data.base64EncodedString() == code, Set(data).count >= 16
        else { throw Failure.invalidCode }
        bytes = data
    }

    static func generate() throws -> Self {
        var buffer = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, buffer.count, &buffer) == errSecSuccess else {
            throw Failure.generation
        }
        return try Self(code: Data(buffer).base64EncodedString())
    }

    static func load() throws -> Self? {
        guard let value = try KeychainHelper.checkedValue(account: account) else { return nil }
        return try Self(code: value)
    }

    @MainActor
    static func replace(with key: Self?) throws {
        let success: Bool
        if let key {
            success = KeychainHelper.store(key.code, account: account)
        } else {
            success = KeychainHelper.delete(account: account)
        }
        guard success else { throw Failure.keychain }
    }

    func parameters() throws -> NWParameters {
        guard let cipher = tls_ciphersuite_t(rawValue: Self.suite) else { throw Failure.unavailable }
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_append_tls_ciphersuite(options, cipher)
        let secret = bytes.withUnsafeBytes { DispatchData(bytes: $0) }
        let identity = Data("Aetower-Fleet-v2".utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(options, secret as __DispatchData, identity as __DispatchData)
        return NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
    }

    static func authenticated(_ connection: NWConnection) -> Bool {
        guard let tls = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else {
            return false
        }
        return sec_protocol_metadata_get_negotiated_tls_ciphersuite(tls.securityProtocolMetadata).rawValue == suite
    }
}
