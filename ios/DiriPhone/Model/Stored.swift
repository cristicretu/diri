import Foundation
import os

/// How this phone writes down what it keeps. Every payload says which version
/// of its shape it is (`schemaVersion`). Older ones are brought forward by a
/// step written for them, and one that cannot be read is put aside for a
/// later build rather than dropped.
///
/// To change a stored shape: copy the current type to a frozen `V<n>`, change
/// the live one, raise the version, and write `migrate<n>To<n+1>`. A frozen
/// type never changes again and nothing live depends on it.
enum Stored {
    enum Problem: Error, Equatable {
        /// Written by a later Diri: nothing is wrong with it.
        case newer(Int)
        /// Says where it went wrong, never what was there: notes are private
        /// and the paired Macs carry their tokens.
        case unreadable(String)
    }

    static let log = Logger(subsystem: "dev.dirijor.ios", category: "storage")

    /// 0 is everything written before versions were.
    static func version(of data: Data) throws -> Int {
        struct Stamp: Decodable { var schemaVersion: Int? }
        do {
            return try JSONDecoder().decode(Stamp.self, from: data).schemaVersion ?? 0
        } catch let DecodingError.typeMismatch(_, context) where context.codingPath.isEmpty {
            return 0 // A bare list, which has nowhere to say.
        } catch {
            throw Problem.unreadable(place(of: error))
        }
    }

    static func decode<Value: Decodable>(_ type: Value.Type, from data: Data) throws -> Value {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw Problem.unreadable(place(of: error))
        }
    }

    /// What `value` is stored as, read back first: a mistake in a migration
    /// shows here, while the original is still in place.
    static func checked<Value: Equatable>(_ value: Value, encode: (Value) throws -> Data, decode: (Data) throws -> Value) throws -> Data {
        let data = try encode(value)
        guard try decode(data) == value else { throw Problem.unreadable("changed by its round trip") }
        return data
    }

    private static func place(of error: Error) -> String {
        func path(_ context: DecodingError.Context) -> String {
            context.codingPath.isEmpty ? "the top level" : context.codingPath.map(\.stringValue).joined(separator: ".")
        }
        return switch error {
        case let DecodingError.keyNotFound(key, context): "no \(key.stringValue) in \(path(context))"
        case let DecodingError.typeMismatch(_, context): "wrong type at \(path(context))"
        case let DecodingError.valueNotFound(_, context): "nothing at \(path(context))"
        case let DecodingError.dataCorrupted(context): "damaged at \(path(context))"
        default: "not decodable"
        }
    }
}
