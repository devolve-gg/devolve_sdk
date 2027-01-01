// Run locally on the signing Mac. Only public files go in the output directory.
import CryptoKit
import Foundation
import Security

typealias Root = Curve25519.Signing.PrivateKey
let files = FileManager.default
let home = files.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/Devolve/CLI Signing")
let backup = home.appendingPathComponent("root.aesgcm")
let service = "Devolve CLI root recovery"
let args = CommandLine.arguments

func fail(_ reason: String) -> Never {
    FileHandle.standardError.write(Data((reason + "\n").utf8))
    exit(1)
}

func query(_ root: String) -> [String: Any] {
    [kSecClass as String: kSecClassGenericPassword,
     kSecAttrService as String: service,
     kSecAttrAccount as String: root,
     kSecAttrSynchronizable as String: false]
}

func generate() throws -> String {
    guard !files.fileExists(atPath: backup.path) else { fail("Root already exists. Use authorize.") }
    try files.createDirectory(at: home, withIntermediateDirectories: true,
                              attributes: [.posixPermissions: 0o700])
    let root = Root()
    let pub = root.publicKey.rawRepresentation.base64EncodedString()
    let key = SymmetricKey(size: .bits256)
    let encrypted = try AES.GCM.seal(root.rawRepresentation, using: key).combined!
    var attrs = query(pub)
    attrs[kSecAttrLabel as String] = service
    attrs[kSecValueData as String] = key.withUnsafeBytes { Data($0).base64EncodedData() }
    let status = SecItemAdd(attrs as CFDictionary, nil)
    guard status == errSecSuccess else { fail("Could not save recovery key in Keychain (\(status)).") }
    try encrypted.write(to: backup, options: .withoutOverwriting)
    return pub
}

func unlock(_ pub: String) throws -> Root {
    var attrs = query(pub)
    attrs[kSecReturnData as String] = true
    var item: CFTypeRef?
    let status = SecItemCopyMatching(attrs as CFDictionary, &item)
    guard status == errSecSuccess, let encoded = item as? Data,
          let bytes = Data(base64Encoded: encoded), bytes.count == 32 else {
        fail("Unable to read the recovery key from Keychain (\(status)).")
    }
    let box = try AES.GCM.SealedBox(combined: Data(contentsOf: backup))
    let root = try Root(rawRepresentation: AES.GCM.open(box, using: SymmetricKey(data: bytes)))
    guard root.publicKey.rawRepresentation.base64EncodedString() == pub else { fail("Wrong root key.") }
    return root
}

func run() throws {
    guard (4...11).contains(args.count), ["init", "authorize"].contains(args[1]) else {
        fail("Usage: swift tool/release_root.swift init|authorize DIRECTORY PUBLIC_RELEASE_KEY ...")
    }
    let dir = URL(fileURLWithPath: args[2], isDirectory: true)
    let keys = Array(args.dropFirst(3))
    guard Set(keys).count == keys.count, keys.allSatisfy({
        guard let bytes = Data(base64Encoded: $0) else { return false }
        return bytes.count == 32 && bytes.base64EncodedString() == $0
    }) else { fail("Expected unique base64 Ed25519 public keys.") }
    let pin = dir.appendingPathComponent("root.pub")
    let policy = dir.appendingPathComponent("release-keys.json")
    let sig = dir.appendingPathComponent("release-keys.json.sig")
    var version = 1
    let pub: String
    if args[1] == "init" {
        guard !files.fileExists(atPath: dir.path) else { fail("Use a new output directory.") }
        try files.createDirectory(at: dir, withIntermediateDirectories: true)
        pub = try generate()
        try Data((pub + "\n").utf8).write(to: pin, options: .withoutOverwriting)
    } else {
        pub = try String(contentsOf: pin, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let current = try Data(contentsOf: policy)
        let verifier = try Curve25519.Signing.PublicKey(rawRepresentation: Data(base64Encoded: pub) ?? Data())
        guard try verifier.isValidSignature(Data(contentsOf: sig), for: current),
              let data = try JSONSerialization.jsonObject(with: current) as? [String: Any],
              let previous = data["version"] as? Int else { fail("Invalid previous authorization.") }
        version = previous + 1
    }
    guard !keys.contains(pub) else { fail("The root must never be a release key.") }
    let root = try unlock(pub)
    let expiry = Int(Date().timeIntervalSince1970) + 180 * 86400
    let data = try JSONSerialization.data(withJSONObject: [
        "type": "devolve-cli-release-keys", "format": 1, "version": version,
        "expires": expiry, "keys": keys
    ], options: [.sortedKeys, .withoutEscapingSlashes]) + Data([10])
    let signature = try root.signature(for: data)
    guard root.publicKey.isValidSignature(signature, for: data) else { fail("Signature check failed.") }
    try data.write(to: policy, options: .atomic)
    try signature.write(to: sig, options: .atomic)
    print("Verified encrypted root and signed authorization \(version), expires \(Date(timeIntervalSince1970: Double(expiry))).")
    print("Encrypted backup: \(backup.path)")
}

umask(0o077)
do { try run() } catch { fail("Root operation failed. Check the Keychain item, backup and file permissions.") }
