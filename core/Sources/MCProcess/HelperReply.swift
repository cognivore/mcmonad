import Foundation

extension Helper {
    /// Put this first in a version-one reply. Reject future layouts before reading their fields.
    package struct Version1: Decodable, Equatable, Sendable {
        package static let number = 1

        package init(from decoder: Decoder) throws {
            let version = try decoder.singleValueContainer().decode(Int.self)
            guard version == Self.number else { throw ReplyError.version(version) }
        }
    }

    package enum ReplyError: Error, Equatable, Sendable, CustomStringConvertible {
        case version(Int)
        case malformed(reply: String, path: [String], reason: String)

        package var description: String {
            switch self {
            case .version(let number):
                "Received protocol \(number). Install a matching helper for protocol \(Version1.number)."
            case .malformed(let reply, let path, let reason):
                "Could not read \(([reply] + path).joined(separator: ".")) because \(reason)."
            }
        }
    }

    /// For fixed schemas only. Retain the expected field or array index, never a value,
    /// decoder description, or a dictionary key supplied by the helper.
    package static func decode<T: Decodable>(_ type: T.Type, from data: Data, using decoder: JSONDecoder = JSONDecoder()) -> Result<T, ReplyError> {
        func malformed(_ reason: String, _ path: [any CodingKey] = []) -> Result<T, ReplyError> {
            .failure(.malformed(reply: String(describing: type), path: path.map(\.stringValue), reason: reason))
        }
        do { return .success(try decoder.decode(type, from: data)) }
        catch let failure as ReplyError { return .failure(failure) }
        catch DecodingError.keyNotFound(let key, let c) { return malformed("a required field is missing", c.codingPath + [key]) }
        catch DecodingError.valueNotFound(_, let c) { return malformed("a required value is absent", c.codingPath) }
        catch DecodingError.typeMismatch(let expected, let c) { return malformed("a value of type \(expected) was expected", c.codingPath) }
        catch DecodingError.dataCorrupted(let c) { return malformed("the data is invalid", c.codingPath) }
        catch { return malformed("the decoder could not interpret this response") }
    }
}
