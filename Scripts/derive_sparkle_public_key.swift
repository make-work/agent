import CryptoKit
import Darwin
import Foundation

func fail(_ message: StaticString) -> Never {
    fputs("\(message)\n", stderr)
    exit(1)
}

// Report broken pipes as write failures instead of terminating on SIGPIPE.
signal(SIGPIPE, SIG_IGN)
guard CommandLine.arguments.count == 2 else {
    fail("Expected one private key file path or - for stdin")
}

let path = CommandLine.arguments[1]
let limit = 1024
var input = Data()
do {
    let source = path == "-" ? FileHandle.standardInput : try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
    // Allow short reads and probe one byte beyond the limit to detect overflow.
    while let chunk = try source.read(upToCount: limit + 1 - input.count), !chunk.isEmpty {
        input.append(chunk)
        guard input.count <= limit else {
            fail("Sparkle private key input is too large")
        }
    }
} catch {
    fail("Cannot read Sparkle private key")
}

guard let encoded = String(data: input, encoding: .utf8) else {
    fail("Sparkle private key is not valid UTF-8")
}
let trimmed = encoded.trimmingCharacters(in: CharacterSet(charactersIn: " \t\n\u{0B}\u{0C}\r"))
guard !trimmed.isEmpty, let secret = Data(base64Encoded: trimmed), secret.base64EncodedString() == trimmed else {
    fail("Sparkle private key is not canonical base64")
}
guard secret.count == 32 else {
    fail("Sparkle private key must decode to a 32-byte seed")
}

let output: String
do {
    let key = try Curve25519.Signing.PrivateKey(rawRepresentation: secret)
    output = key.publicKey.rawRepresentation.base64EncodedString() + "\n"
} catch {
    fail("Cannot derive Sparkle public key")
}

do {
    try FileHandle.standardOutput.write(contentsOf: Data(output.utf8))
} catch {
    fail("Cannot write Sparkle public key")
}
