// Ed25519 signatures for Macap's update .dmg. The app holds the public key (`Updater.publicKey` in main.swift) and
// installs an update only when the .dmg matches the signature uploaded next to it.
//
//   swift tools/sign_update.swift genkey <private-key-file>    new key pair: writes the private key (mode 0600), prints the public key
//   swift tools/sign_update.swift sign <file> <private-key-file>    prints the base64 signature of <file>
//   swift tools/sign_update.swift verify <file> <signature-base64> <public-key-base64>    exit 0 when valid
//   swift tools/sign_update.swift public <private-key-file>    prints the public key of a private key
//
// Keep the private key out of the repository and back it up: without it, later versions cannot be signed for the
// one-click update of copies already installed.
import CryptoKit
import Foundation

func die(_ s: String) -> Never { FileHandle.standardError.write((s + "\n").data(using: .utf8)!); exit(1) }
func key(_ path: String) -> Curve25519.Signing.PrivateKey {
    guard let b = try? String(contentsOfFile: path, encoding: .utf8), let d = Data(base64Encoded: b.trimmingCharacters(in: .whitespacesAndNewlines)),
          let k = try? Curve25519.Signing.PrivateKey(rawRepresentation: d) else { die("cannot read a private key from \(path)") }
    return k
}

let a = CommandLine.arguments
switch a.count > 1 ? a[1] : "" {
case "genkey" where a.count == 3:
    if FileManager.default.fileExists(atPath: a[2]) { die("\(a[2]) exists; refusing to overwrite a signing key") }
    let k = Curve25519.Signing.PrivateKey()
    try? FileManager.default.createDirectory(atPath: (a[2] as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    guard FileManager.default.createFile(atPath: a[2], contents: k.rawRepresentation.base64EncodedData(), attributes: [.posixPermissions: 0o600]) else { die("cannot write \(a[2])") }
    print(k.publicKey.rawRepresentation.base64EncodedString())
case "sign" where a.count == 4:
    guard let data = FileManager.default.contents(atPath: a[2]) else { die("cannot read \(a[2])") }
    guard let sig = try? key(a[3]).signature(for: data) else { die("signing failed") }
    print(sig.base64EncodedString())
case "verify" where a.count == 5:
    guard let data = FileManager.default.contents(atPath: a[2]), let sig = Data(base64Encoded: a[3]), let pk = Data(base64Encoded: a[4]),
          let pub = try? Curve25519.Signing.PublicKey(rawRepresentation: pk) else { die("bad arguments") }
    if pub.isValidSignature(sig, for: data) { print("valid") } else { die("INVALID signature") }
case "public" where a.count == 3:
    print(key(a[2]).publicKey.rawRepresentation.base64EncodedString())
default:
    die("usage: sign_update.swift genkey <key> | sign <file> <key> | verify <file> <sig> <pubkey> | public <key>")
}
