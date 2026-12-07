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

    func key(for fileURL: URL, provider: String, model: String, language: String?, preprocessing: Bool, vocabularyTerms: [String] = []) -> TranscriptionCacheKey? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let size = attrs[.size] as? NSNumber,
              let mod = attrs[.modificationDate] as? Date else { return nil }
        
        let byteCount = size.uint64Value
        let contentHash = generateContentHash(for: fileURL, fileSize: byteCount)
        
        return TranscriptionCacheKey(
            fileSize: byteCount,
            fileMod: mod.timeIntervalSince1970,
            provider: provider,
            model: model,
            language: language,
            preprocessing: preprocessing,
            contentHash: contentHash,
            vocabularyTerms: vocabularyTerms
        )
    }
    
    // Fast content fingerprinting using seek-based beginning, middle, and end slices
    // without reading the whole audio file into memory twice.
    private func generateContentHash(for fileURL: URL, fileSize: UInt64) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return nil }
        defer { try? handle.close() }

        let count = Int(min(fileSize, UInt64(Int.max)))
        let sampleSize = min(128, count / 4)
        var hashData = Data()
        hashData.reserveCapacity(sampleSize * 3 + 16)

        func readSlice(offset: Int, length: Int) -> Bool {
            guard length > 0 else { return true }
            do {
                try handle.seek(toOffset: UInt64(offset))
                if let slice = try handle.read(upToCount: length) {
                    hashData.append(slice)
                    return true
                }
                return false
            } catch {
                return false
            }
        }

        if count > sampleSize {
            guard readSlice(offset: 0, length: sampleSize) else { return nil }
            if count > sampleSize * 2 {
                let midPoint = count / 2
                let midStart = max(0, midPoint - sampleSize / 2)
                let midEnd = min(count, midPoint + sampleSize / 2)
                guard readSlice(offset: midStart, length: midEnd - midStart) else { return nil }
            }
            guard readSlice(offset: count - sampleSize, length: sampleSize) else { return nil }
        } else if count > 0 {
            guard readSlice(offset: 0, length: count) else { return nil }
        }

        let digest = SHA256.hash(data: hashData)
        return digest.compactMap { String(format: "%02x", $0) }.joined().prefix(16).description
    }

    func lookup(_ key: TranscriptionCacheKey) -> String? {
        return cache.get(key)
    }

    func store(_ key: TranscriptionCacheKey, result: String) {
        cache.set(key, result)
    }
}
