import Foundation

enum RoomRelay {
    static let alphabet = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"

    static func normalize(_ value: String) -> String {
        value.uppercased().filter { !$0.isWhitespace && $0 != "-" }
    }

    static func valid(_ value: String) -> Bool {
        value.count == 4 && value.allSatisfy { alphabet.contains($0) }
    }
}
