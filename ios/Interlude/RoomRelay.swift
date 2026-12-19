import CryptoKit
import Foundation

struct RoomRelay {
    let url: URL
    let code: String
    let voiceKey: String?
    private static let prefix = "INTERLUDE-R3:"
    static func isInvite(_ value: String) -> Bool {
        #if canImport(interlude_ffiFFI)
        return isRelayInvite(value: value)
        #else
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.hasPrefix(prefix) || text.hasPrefix("INTERLUDE-R1:") || text.hasPrefix("INTERLUDE-R2:")
        #endif
    }
    private static let domain = "[a-z0-9][a-z0-9-]{0,62}\\.[a-z0-9][a-z0-9-]{0,62}\\.workers\\.dev"
    private static let token = "[a-f0-9]{32}"

    static func compatibleInvite(_ value: String) throws -> String {
        let guest = try RoomRelay(endpoint: "", incoming: value)
        guard let host = guest.url.host,
              let items = URLComponents(url: guest.url, resolvingAgainstBaseURL: false)?.queryItems,
              let key = items.first(where: { $0.name == "key" })?.value else { throw invalidInvite }
        let room = guest.url.lastPathComponent
        if let voiceKey = guest.voiceKey { return "INTERLUDE-R2:\(host):\(room):\(key):\(voiceKey)" }
        return "INTERLUDE-R1:\(host):\(room):\(key)"
    }

    init(endpoint: String, incoming: String?, hostingKey: String = "") throws {
        #if canImport(interlude_ffiFFI)
        do {
            let session: FfiRelaySession
            if let incoming {
                session = try joinRelayInvite(value: incoming)
            } else {
                session = try hostRelayRoom(address: endpoint, hostingKey: hostingKey)
            }
            guard let parsed = URL(string: session.url) else {
                throw Self.failure("Enter a valid Interlude relay invite.")
            }
            url = parsed
            code = session.code
            voiceKey = session.voiceKey
            return
        } catch {
            throw Self.failure(InterludeCoreBridge.errorMessage(error, fallback: "Enter a valid Interlude relay invite."))
        }
        #else
        if let incoming {
            let parts = incoming.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":", omittingEmptySubsequences: false)
            if parts.first == "INTERLUDE-R3" {
                guard parts.count == 3 else { throw Self.invalidInvite }
                let host = "\(parts[1]).workers.dev"
                let payload = parts[2]
                guard Self.matches(host[...], Self.domain),
                      Self.matches(payload, "(?:[A-Za-z0-9_-]{43}|[A-Za-z0-9_-]{86})"),
                      let bytes = Self.decodePayload(payload), bytes.count == 32 || bytes.count == 64 else {
                    throw Self.invalidInvite
                }
                let room = Self.hex(bytes.prefix(16))
                let guest = Self.hex(bytes[16..<32])
                let voice = bytes.count == 64
                guard let guestURL = URL(string: "wss://\(host)/rooms/\(room)?role=guest&key=\(guest)" + (voice ? "&voice=1" : "")) else {
                    throw Self.invalidInvite
                }
                url = guestURL
                code = ""
                voiceKey = voice ? Self.hex(bytes.suffix(32)) : nil
                return
            }
            let voice = parts.count == 5 && parts[0] == "INTERLUDE-R2" && Self.matches(parts[4], "[a-f0-9]{64}")
            let legacy = parts.count == 4 && parts[0] == "INTERLUDE-R1"
            guard voice || legacy, Self.matches(parts[1], Self.domain),
                  Self.matches(parts[2], Self.token), Self.matches(parts[3], Self.token),
                  let url = URL(string: "wss://\(parts[1])/rooms/\(parts[2])?role=guest&key=\(parts[3])" + (voice ? "&voice=1" : "")) else {
                throw Self.invalidInvite
            }
            self.url = url
            code = ""
            voiceKey = voice ? String(parts[4]) : nil
        } else {
            var host = endpoint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if host.hasPrefix("https://") { host.removeFirst(8) }
            if host.hasSuffix("/") { host.removeLast() }
            guard Self.matches(host[...], Self.domain) else { throw Self.failure("Enter your relay’s workers.dev address.") }
            let secret = Self.randomToken()
            let guestBytes = withUnsafeBytes(of: UUID().uuid) { Data($0) }
            let guest = Self.hex(guestBytes)
            let roomBytes = Data(SHA256.hash(data: Data(secret.utf8)).prefix(16))
            let room = Self.hex(roomBytes)
            var payload = roomBytes + guestBytes
            let address = host.dropLast(".workers.dev".count)
            let serviceKey = hostingKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let root = "wss://\(host)/rooms/\(room)?role=host&key=\(secret)&invite=\(guest)"
            if serviceKey.isEmpty {
                guard let url = URL(string: root) else { throw Self.failure("Enter your relay’s workers.dev address.") }
                self.url = url
                code = "\(Self.prefix)\(address):\(Self.base64url(payload))"
                voiceKey = nil
                return
            }
            guard Self.matches(serviceKey[...], "[a-f0-9]{64}") else { throw Self.failure("Enter the 64-character voice hosting key.") }
            let signature = HMAC<SHA256>.authenticationCode(for: Data("interlude-voice:\(room)".utf8),
                                                            using: SymmetricKey(data: Data(serviceKey.utf8)))
            let proof = signature.map { String(format: "%02x", $0) }.joined()
            var bytes = [UInt8](repeating: 0, count: 32)
            var random = SystemRandomNumberGenerator()
            for index in bytes.indices { bytes[index] = UInt8.random(in: .min ... .max, using: &random) }
            let key = Self.hex(bytes)
            payload.append(contentsOf: bytes)
            guard let url = URL(string: root + "&voice=1&proof=" + proof) else {
                throw Self.failure("Enter your relay’s workers.dev address.")
            }
            self.url = url
            code = "\(Self.prefix)\(address):\(Self.base64url(payload))"
            voiceKey = key
        }
        #endif
    }

    private static func matches(_ text: Substring, _ pattern: String) -> Bool {
        String(text).range(of: "\\A\(pattern)\\z", options: .regularExpression) != nil
    }

    private static func randomToken() -> String { UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "") }

    private static var invalidInvite: NSError { failure("Enter a valid Interlude relay invite.") }

    private static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func base64url(_ bytes: Data) -> String {
        bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func decodePayload(_ payload: Substring) -> Data? {
        let normal = payload.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padded = normal + String(repeating: "=", count: (4 - normal.count % 4) % 4)
        guard let bytes = Data(base64Encoded: padded), base64url(bytes) == payload else { return nil }
        return bytes
    }

    private static func failure(_ text: String) -> NSError {
        NSError(domain: "Interlude.RoomRelay", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
    }
}
