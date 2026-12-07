import Foundation
import OSLog
import os.signpost

struct GroqHTTPClient {
    let apiKeyProvider: () -> String?
    private let customSession: URLSession?
    private let retryBaseDelay: TimeInterval
    static let spLog = OSLog(subsystem: AppConfig.bundleIdentifier, category: "Network-SP")

    init(
        apiKeyProvider: @escaping () -> String?,
        session: URLSession? = nil,
        retryBaseDelay: TimeInterval = 0.5
    ) {
        self.apiKeyProvider = apiKeyProvider
        self.customSession = session
        self.retryBaseDelay = retryBaseDelay
    }

    static let session: URLSession = {
        let cfg = NetworkConfiguration.createConfiguration(timeout: 10, maxConnections: 8)
        cfg.timeoutIntervalForResource = 30
        cfg.connectionProxyDictionary = nil // Direct connections
        return URLSession(configuration: cfg, delegate: GroqURLSessionDelegate.shared, delegateQueue: nil)
    }()

    private func authHeader() throws -> String {
        guard let rawKey = apiKeyProvider() else { throw ProviderError.missingAPIKey }
        let key = KeychainService.normalizedSecret(rawKey)
        guard !key.isEmpty else { throw ProviderError.missingAPIKey }
        guard KeychainService.isPlausibleGroqAPIKey(key) else {
            throw ProviderError.invalidAPIKey("Expected a Groq key beginning with gsk_ and no whitespace.")
        }
        return "Bearer \(key)"
    }

    struct MultipartFile {
        let fieldName: String
        let filename: String
        let mimeType: String
        let data: Data

        // Convenience initializer for direct Data upload
        init(fieldName: String, filename: String, mimeType: String, data: Data) {
            self.fieldName = fieldName
            self.filename = filename
            self.mimeType = mimeType
            self.data = data
        }
    }

    func postMultipart(to url: URL, fields: [String: String], files: [MultipartFile], timeout: TimeInterval, context: String? = nil) async throws -> Data {
        let reqId = UUID().uuidString
        AppLog.network.log("POST Multipart [\(context ?? "-", privacy: .public)] to \(url.absoluteString, privacy: .public) with \(files.count, privacy: .public) file(s) req=\(reqId, privacy: .public)")
        let totalBytes = files.reduce(0) { $0 + $1.data.count }
        os_signpost(.event, log: Self.spLog, name: "HW.net.upload.prepare", "req=%{public}@ bytes=%{public}ld files=%{public}ld", reqId, totalBytes, files.count)
        let boundary = "Boundary-\(UUID().uuidString)"
        var body = Data()
        // Pre-reserve capacity to minimize reallocations during multipart assembly
        let filesBytes = files.reduce(0) { $0 + $1.data.count }
        let estimatedOverhead = (fields.count * 128) + (files.count * 512) + 1024
        body.reserveCapacity(filesBytes + estimatedOverhead)

        func append(_ string: String) { body.append(string.data(using: .utf8)!) }

        for (name, value) in fields {
            append("--\(boundary)\r\n")
            append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
            append("\(value)\r\n")
        }

        for file in files {
            append("--\(boundary)\r\n")
            append("Content-Disposition: form-data; name=\"\(file.fieldName)\"; filename=\"\(file.filename)\"\r\n")
            append("Content-Type: \(file.mimeType)\r\n\r\n")
            body.append(file.data)
            append("\r\n")
        }

        append("--\(boundary)--\r\n")

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue(try authHeader(), forHTTPHeaderField: "Authorization")
        request.setValue(context ?? "-", forHTTPHeaderField: "X-WW-Context")
        request.setValue(reqId, forHTTPHeaderField: "X-WW-Request-ID")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("gzip, deflate, br, lzfse", forHTTPHeaderField: "Accept-Encoding")
        request.networkServiceType = .voice

        request.httpBody = body

        AppLog.network.log("Multipart body ready req=\(reqId, privacy: .public) bytes=\(body.count, privacy: .public) timeout=\(timeout, format: .fixed(precision: 1), privacy: .public)s")
        return try await CloudHTTPRetry.perform(
            request: request,
            session: customSession ?? Self.session,
            spLog: Self.spLog,
            context: context,
            retryableURLErrorCodes: [
                NSURLErrorTimedOut,
                NSURLErrorNetworkConnectionLost,
                NSURLErrorCannotFindHost,
                NSURLErrorCannotConnectToHost
            ],
            baseDelay: retryBaseDelay
        )
    }
}

// MARK: - URLSession delegate
final class GroqURLSessionDelegate: NSObject, URLSessionTaskDelegate {
    static let shared = GroqURLSessionDelegate()

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard let tx = metrics.transactionMetrics.last else { return }
        let proto = tx.networkProtocolName ?? "<unknown>"
        let dns = tx.domainLookupEndDate?.timeIntervalSince(tx.domainLookupStartDate ?? tx.fetchStartDate ?? Date())
        let connect = tx.connectEndDate?.timeIntervalSince(tx.connectStartDate ?? tx.domainLookupEndDate ?? tx.fetchStartDate ?? Date())
        let tls = tx.secureConnectionEndDate?.timeIntervalSince(tx.secureConnectionStartDate ?? tx.connectStartDate ?? tx.fetchStartDate ?? Date())
        let req = tx.request
        let reqId = req.value(forHTTPHeaderField: "X-WW-Request-ID") ?? "?"
        let ctx = req.value(forHTTPHeaderField: "X-WW-Context") ?? "-"
        let ttfb = tx.responseStartDate?.timeIntervalSince(tx.requestStartDate ?? tx.fetchStartDate ?? Date())
        let transfer = tx.responseEndDate?.timeIntervalSince(tx.responseStartDate ?? tx.responseEndDate ?? Date())
        AppLog.network.log("Metrics req=\(reqId) ctx=\(ctx) proto=\(proto) dns=\(dns ?? -1)s connect=\(connect ?? -1)s tls=\(tls ?? -1)s ttfb=\(ttfb ?? -1)s transfer=\(transfer ?? -1)s")
    }
}
