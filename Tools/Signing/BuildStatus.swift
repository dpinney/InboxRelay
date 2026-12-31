// Private helper for the existing trusted upload job. Read the PEM and
// preencoded signing input over pipes. Never print key material or errors.
import CryptoKit
import Foundation

do {
    guard let input = readLine(), !input.isEmpty else { exit(1) }
    var lines: [String] = []
    while let line = readLine() { lines.append(line) }
    let key = try P256.Signing.PrivateKey(pemRepresentation: lines.joined(separator: "\n"))
    let signature = try key.signature(for: Data(input.utf8))
    print(signature.rawRepresentation.base64EncodedString())
} catch {
    exit(1)
}
