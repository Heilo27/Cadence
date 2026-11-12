import Testing
import Foundation
import CryptoKit
@testable import Cadence

/// The prosody cache is keyed by `ProsodyStore.key`. Existing users have maps on disk under the
/// old keys, so the key function must stay byte-identical (TASK-032 replaced `String(format:)`
/// with a lookup table for speed).
struct ProsodyStoreKeyTests {

    /// The implementation as it was before TASK-032.
    private static func legacyKey(_ sentence: String) -> String {
        let normalized = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        let digest = SHA256.hash(data: Data(normalized.utf8))
        return digest.compactMap { String(format: "%02x", $0) }.joined()
    }

    @Test func knownVectors() {
        #expect(ProsodyStore.key("hello") == "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824")
        #expect(ProsodyStore.key("") == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    }

    @Test func trimsWhitespaceAndNewlines() {
        #expect(ProsodyStore.key("  hello\n") == ProsodyStore.key("hello"))
    }

    @Test func matchesLegacyEncodingExactly() {
        var samples = ["", " ", "A", "It was a dark and stormy night.", "naïve café — “quoted”", "日本語の文", "emoji 🙂 here"]
        for i in 0..<2000 { samples.append("Sentence number \(i), with some words and a \(i * 7919) tail.") }
        for s in samples {
            #expect(ProsodyStore.key(s) == Self.legacyKey(s))
            #expect(ProsodyStore.key(s).count == 64)
        }
    }
}
