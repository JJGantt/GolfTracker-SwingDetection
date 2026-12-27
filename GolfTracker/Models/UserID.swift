import Foundation

/// A user's id as text, always in the upper case Swift writes a UUID in.
/// Postgres answers in lower case and the session's own id is upper case, so
/// a plain `==` between the two was never true.
@propertyWrapper
struct UserID: Codable, Hashable, Sendable {
    let wrappedValue: String

    init(wrappedValue: String) { self.wrappedValue = wrappedValue.uppercased() }

    init(from decoder: Decoder) throws {
        self.init(wrappedValue: try decoder.singleValueContainer().decode(String.self))
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(wrappedValue)
    }
}
