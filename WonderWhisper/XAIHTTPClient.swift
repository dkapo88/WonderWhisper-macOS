import Foundation
import OSLog
import os.signpost

struct XAIHTTPClient {
    struct MultipartFile {
        let fieldName: String
        let filename: String
        let mimeType: String
        let data: Data
    }

    let apiKeyProvider: () -> String?
    private let customSession: URLSession?
    private let retryBaseDelay: TimeInterval

    init(
        apiKeyProvider: @escaping () -> String?,
        session: URLSession? = nil,
        retryBaseDelay: TimeInterval = 0.5
    ) {
        self.apiKeyProvider = apiKeyProvider
        self.customSession = session
        self.retryBaseDelay = retryBaseDelay
    }

    private static let spLog = OSLog(
        subsystem: "com.danekapoor.hermeswhisper",
        category: "XAI-Network-SP"
    )

    private static let session: URLSession = {
        let cfg = NetworkConfiguration.createConfiguration(timeout: 120, maxConnections: 8)
        cfg.timeoutIntervalForResource = 300
        return URLSession(configuration: cfg)
    }()

    private func authHeader() throws -> String {
        guard let rawKey = apiKeyProvider() else { throw ProviderError.missingAPIKey }
        let key = KeychainService.normalizedSecret(rawKey)
        guard !key.isEmpty else { throw ProviderError.missingAPIKey }
        return "Bearer \(key)"
    }

    func postMultipart(
        to url: URL,
        fields: [(String, String)],
        file: MultipartFile,
        timeout: TimeInterval,
        context: String?
    ) async throws -> Data {
        let reqID = UUID().uuidString
        let boundary = "Boundary-\(UUID().uuidString)"
        var body = Data()
        let estimatedOverhead = (fields.count * 128) + 512 + 1024
        body.reserveCapacity(file.data.count + estimatedOverhead)

        func append(_ string: String) {
            body.append(string.data(using: .utf8)!)
        }

        for (name, value) in fields {
            append("--\(boundary)\r\n")
            append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
            append("\(value)\r\n")
        }

        append("--\(boundary)\r\n")
        append("Content-Disposition: form-data; name=\"\(file.fieldName)\"; filename=\"\(file.filename)\"\r\n")
        append("Content-Type: \(file.mimeType)\r\n\r\n")
        body.append(file.data)
        append("\r\n")
        append("--\(boundary)--\r\n")

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(try authHeader(), forHTTPHeaderField: "Authorization")
        request.setValue(context ?? "-", forHTTPHeaderField: "X-WW-Context")
        request.setValue(reqID, forHTTPHeaderField: "X-WW-Request-ID")
        request.networkServiceType = .voice
        request.httpBody = body

        let signpostID = OSSignpostID(log: Self.spLog)
        os_signpost(
            .begin,
            log: Self.spLog,
            name: "XAIUpload",
            signpostID: signpostID,
            "req=%{public}s bytes=%{public}lu",
            reqID,
            UInt(body.count)
        )
        defer {
            os_signpost(.end, log: Self.spLog, name: "XAIUpload", signpostID: signpostID)
        }

        return try await CloudHTTPRetry.perform(
            request: request,
            session: customSession ?? Self.session,
            spLog: Self.spLog,
            context: context,
            baseDelay: retryBaseDelay
        )
    }
}
