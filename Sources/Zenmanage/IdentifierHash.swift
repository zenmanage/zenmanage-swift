import CryptoKit
import Foundation

/// How a rules file lists the identifiers of its `context` and `segment` rules.
///
/// A file with an `identifier_hash` marker lists them as digests, so the evaluating context's
/// identifier has to be hashed the same way before it is compared. Rollout bucketing isn't
/// affected: it always uses the raw identifier.
enum IdentifierMatching: Equatable, Sendable {
    /// No marker: identifiers are listed as they are.
    case raw
    /// Listed as the lowercase hex of the SHA-256 of `salt:identifier`, in UTF-8.
    case sha256(salt: String)
    /// A marker with an algorithm this release doesn't know, or with no usable salt. No
    /// `context` or `segment` rule can match, negated or not.
    case unmatchable

    private static let hexDigits = Array("0123456789abcdef".utf8)

    /// The form the file lists this identifier in, or nil when it can't be worked out.
    ///
    /// The identifier and the salt are hashed exactly as they are: nothing is trimmed,
    /// lowercased or normalized, and the salt is never decoded.
    func listedForm(of identifier: String) -> String? {
        switch self {
        case .raw:
            return identifier
        case let .sha256(salt):
            var hex: [UInt8] = []
            hex.reserveCapacity(SHA256.byteCount * 2)

            for byte in SHA256.hash(data: Data("\(salt):\(identifier)".utf8)) {
                hex.append(Self.hexDigits[Int(byte >> 4)])
                hex.append(Self.hexDigits[Int(byte & 0x0F)])
            }

            return String(decoding: hex, as: UTF8.self)
        case .unmatchable:
            return nil
        }
    }
}

/// Decodes the value of `identifier_hash`.
extension IdentifierMatching: Decodable {
    private enum CodingKeys: String, CodingKey {
        case algorithm
        case salt
    }

    /// Never throws. A marker that can't be read still says the identifiers aren't raw, so it
    /// is `unmatchable`, and the rest of the file keeps evaluating.
    init(from decoder: Decoder) {
        guard
            let container = try? decoder.container(keyedBy: CodingKeys.self),
            (try? container.decode(String.self, forKey: .algorithm)) == "sha256",
            let salt = try? container.decode(String.self, forKey: .salt),
            !salt.isEmpty
        else {
            self = .unmatchable
            return
        }

        self = .sha256(salt: salt)
    }
}
