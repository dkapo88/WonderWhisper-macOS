import Foundation
import CryptoKit

struct TranscriptionCacheKey: Hashable {
    let fileSize: UInt64
    let fileMod: TimeInterval
    let provider: String
    let model: String
    let language: String?
    let preprocessing: Bool
    let contentHash: String? // Audio content fingerprint for better deduplication
    let vocabularySignature: String?
    
    init(fileSize: UInt64,
         fileMod: TimeInterval,
         provider: String,
         model: String,
         language: String?,
         preprocessing: Bool,
         contentHash: String? = nil,
         vocabularyTerms: [String] = []) {
        self.fileSize = fileSize
        self.fileMod = fileMod
        self.provider = provider
        self.model = model
        self.language = language
        self.preprocessing = preprocessing
        self.contentHash = contentHash
        self.vocabularySignature = Self.signature(for: vocabularyTerms)
    }

    private static func signature(for terms: [String]) -> String? {
        let normalized = terms
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
            .sorted()
        guard !normalized.isEmpty else { return nil }
        let data = Data(normalized.joined(separator: "\u{1F}").utf8)
        let digest = SHA256.hash(data: data)
        return digest.compactMap { String(format: "%02x", $0) }.joined().prefix(16).description
    }
}

final class TranscriptionCache {
    static let shared = TranscriptionCache()
    private let cache = LRUCache<TranscriptionCacheKey, String>(capacity: 50, ttl: 900) // Reduced: 50 entries, 15min TTL

    private init() {}

    /// The context label of a dictation that has just been recorded. Its file is new, so a
    /// lookup could only miss, and hashing it for one would read the whole file a second time.
    static let freshRecordingContext = "hotkey"

    /// The key to look up before transcribing `fileURL`, or nil for a recording that was only
    /// just made (`context` is `freshRecordingContext`): nothing can be cached for it yet.
    func lookupKey(for fileURL: URL, provider: String, model: String, language: String?,
                   vocabularyTerms: [String] = [], context: String?) -> TranscriptionCacheKey? {
        guard context != Self.freshRecordingContext else { return nil }
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return key(for: fileURL, data: data, provider: provider, model: model, language: language,
                   vocabularyTerms: vocabularyTerms)
    }

    /// The key for a file whose bytes the caller has already read (its upload body), so the file
    /// is not read again. Equal to the key a later lookup computes for the same file.
    func key(for fileURL: URL, data: Data, provider: String, model: String, language: String?,
             vocabularyTerms: [String] = []) -> TranscriptionCacheKey? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let size = attrs[.size] as? NSNumber,
              let mod = attrs[.modificationDate] as? Date else { return nil }

        return TranscriptionCacheKey(
            fileSize: size.uint64Value,
            fileMod: mod.timeIntervalSince1970,
            provider: provider,
            model: model,
            language: language,
            preprocessing: false,
            contentHash: generateContentHash(for: data),
            vocabularyTerms: vocabularyTerms
        )
    }

    // Fast content fingerprinting using first, middle and last audio samples
    private func generateContentHash(for data: Data) -> String {
        // Reduced sample size for better performance
        let sampleSize = min(128, data.count / 4) // Reduced from 256 to 128
        var hashData = Data()
        
        // Beginning samples
        if data.count > sampleSize {
            hashData.append(data.prefix(sampleSize))
        }
        
        // Middle samples
        if data.count > sampleSize * 2 {
            let midPoint = data.count / 2
            let midStart = max(0, midPoint - sampleSize / 2)
            let midEnd = min(data.count, midPoint + sampleSize / 2)
            hashData.append(data[midStart..<midEnd])
        }
        
        // End samples  
        if data.count > sampleSize {
            hashData.append(data.suffix(sampleSize))
        } else {
            hashData.append(data) // Small files: hash entire content
        }
        
        let digest = SHA256.hash(data: hashData)
        return digest.compactMap { String(format: "%02x", $0) }.joined().prefix(16).description // 16-char hex
    }

    func lookup(_ key: TranscriptionCacheKey) -> String? {
        return cache.get(key)
    }

    func store(_ key: TranscriptionCacheKey, result: String) {
        cache.set(key, result)
    }
}
