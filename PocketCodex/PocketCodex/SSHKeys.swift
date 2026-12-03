import Foundation
import Security
import Crypto
import NIOSSH
import Citadel

/// The private login key never leaves the iPhone Keychain.
enum SSHKeys {
    private static let service = "cc.shadman.pocketcodex.ssh"
    private static let account = "ed25519-login"

    static func privateKey() throws -> Curve25519.Signing.PrivateKey {
        if let raw = readKeychain() {
            return try Curve25519.Signing.PrivateKey(rawRepresentation: raw)
        }
        let newKey = Curve25519.Signing.PrivateKey()
        let raw = newKey.rawRepresentation
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: raw
        ]
        guard SecItemAdd(query as CFDictionary, nil) == errSecSuccess else {
            throw PocketError.invalidSetup("Could not store the SSH key in Keychain.")
        }
        return newKey
    }

    static func publicKeyLine() throws -> String {
        let key = try privateKey().publicKey.rawRepresentation
        let blob = opensshBlob(type: "ssh-ed25519", key: key)
        return "ssh-ed25519 \(blob.base64EncodedString()) pocket-codex-iphone"
    }

    static func trustedHostKey(_ line: String) throws -> NIOSSHPublicKey {
        let components = line.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ")
        guard components.count >= 2, components[0] == "ssh-ed25519",
              let decoded = Data(base64Encoded: String(components[1])) else {
            throw PocketError.invalidHostKey
        }
        var offset = 0
        func readField() -> Data? {
            guard offset + 4 <= decoded.count else { return nil }
            let count = decoded[offset..<offset+4].reduce(0) { ($0 << 8) | Int($1) }
            offset += 4
            guard count >= 0, offset + count <= decoded.count else { return nil }
            let result = decoded.subdata(in: offset..<(offset + count))
            offset += count
            return result
        }
        guard let type = readField(), String(data: type, encoding: .utf8) == "ssh-ed25519",
              let raw = readField(), raw.count == 32, offset == decoded.count else {
            throw PocketError.invalidHostKey
        }
        return try NIOSSHPublicKey(openSSHPublicKey: "ssh-ed25519 \(components[1])")
    }

    private static func opensshBlob(type: String, key: Data) -> Data {
        var data = Data()
        for field in [Data(type.utf8), key] {
            let n = UInt32(field.count)
            data.append(contentsOf: [UInt8(n >> 24), UInt8(n >> 16), UInt8(n >> 8), UInt8(n)])
            data.append(field)
        }
        return data
    }

    private static func readKeychain() -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var object: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &object) == errSecSuccess else { return nil }
        return object as? Data
    }
}
