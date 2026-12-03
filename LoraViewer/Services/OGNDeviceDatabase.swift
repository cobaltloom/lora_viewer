import Foundation

/// One OGN device database (DDB) entry: the owner's registration and privacy choices.
struct OGNDevice {
    let registration: String?
    let competitionID: String?
    /// false = the owner asked not to be shown at all.
    let isTracked: Bool
    /// false = the owner asked not to be identified; shown by position only, without any name.
    let isIdentified: Bool
}

/// The device database could not be loaded and there is no cache to fall back on.
struct DeviceDatabaseError: LocalizedError {
    let databaseName: String
    /// Why the last download failed, e.g. "インターネット接続がオフラインのようです。"
    let reason: String?

    var errorDescription: String? {
        let message = "機体データベース(\(databaseName))を取得できませんでした。通信状態を確認してください。自動で再試行します。"
        return reason.map { "\(message)\n(\($0))" } ?? message
    }
}

/// A device database in the OGN DDB JSON format, cached on disk and refreshed daily: the OGN DDB
/// itself (`ogn()`) or FlarmNet's export of the same format (`flarmNet()`). OGN's data usage rules
/// require anyone redistributing OGN data to follow the OGN DDB's privacy choices, so positions are
/// not shown until it has been loaded at least once.
actor OGNDeviceDatabase {
    private static let maxAge: TimeInterval = 24 * 3600
    /// After a failed download the next try waits this long, doubling per failure up to `maxRetryInterval`.
    private static let firstRetryInterval: TimeInterval = 30
    private static let maxRetryInterval: TimeInterval = 5 * 60

    private let session: URLSession
    private let name: String
    private let url: URL
    private let cacheFileName: String
    /// Only entries whose registration starts with this are kept; nil keeps everything.
    private let registrationPrefix: String?
    private var devices: [String: OGNDevice]?
    private var loadedAt: Date?
    private var lastDownloadAttempt: Date?
    private var consecutiveFailures = 0
    private var lastFailureReason: String?
    /// The download in flight, shared by every caller and not tied to any of them: the map's polling
    /// restarts (cancelling its fetch) on a source switch or when the view reappears, and a slow
    /// 5 MB download cancelled each time never finished.
    private var downloadTask: Task<Void, Never>?

    private init(name: String, url: URL, cacheFileName: String, registrationPrefix: String?, session: URLSession) {
        self.name = name
        self.url = url
        self.cacheFileName = cacheFileName
        self.registrationPrefix = registrationPrefix
        self.session = session
    }

    /// The OGN DDB (http://ddb.glidernet.org): names and the owners' privacy choices.
    static func ogn(session: URLSession = .shared) -> OGNDeviceDatabase {
        OGNDeviceDatabase(name: "OGN", url: URL(string: "https://ddb.glidernet.org/download/?j=1&t=1")!,
                          cacheFileName: "ogn_ddb.json", registrationPrefix: nil, session: session)
    }

    /// FlarmNet (https://www.flarmnet.org), Japanese registrations only: names for aircraft that are
    /// not in the OGN DDB.
    static func flarmNet(session: URLSession = .shared) -> OGNDeviceDatabase {
        OGNDeviceDatabase(name: "FlarmNet", url: URL(string: "https://www.flarmnet.org/files/ddb.json")!,
                          cacheFileName: "flarmnet_ddb.json", registrationPrefix: "JA", session: session)
    }

    private var cacheURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent(cacheFileName)
    }

    /// Returns the database, downloading it if the cache is missing or over a day old. Falls back to
    /// a stale cache if the download fails; throws only when there is nothing at all.
    func get() async throws -> [String: OGNDevice] {
        if let devices, let loadedAt, Date().timeIntervalSince(loadedAt) < Self.maxAge {
            return devices
        }
        let file = cacheURL
        let modified = (try? FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate]) as? Date
        // Without any cache a failed download would otherwise be retried on every refresh.
        let retryDue = lastDownloadAttempt.map { Date().timeIntervalSince($0) >= retryInterval } ?? true
        if downloadTask == nil, modified.map({ Date().timeIntervalSince($0) >= Self.maxAge }) ?? true, retryDue {
            lastDownloadAttempt = Date()
            downloadTask = Task {
                do {
                    try await self.download(to: file)
                    self.consecutiveFailures = 0
                    self.lastFailureReason = nil
                } catch {
                    self.consecutiveFailures += 1
                    self.lastFailureReason = error.localizedDescription
                }
                self.downloadTask = nil
            }
        }
        await downloadTask?.value
        guard let data = try? Data(contentsOf: file) else {
            throw DeviceDatabaseError(databaseName: name, reason: lastFailureReason)
        }
        let parsed = try Self.parse(data, registrationPrefix: registrationPrefix)
        devices = parsed
        loadedAt = Date()
        return parsed
    }

    /// 30 s, 1 min, 2 min, 4 min, then 5 min.
    private var retryInterval: TimeInterval {
        guard consecutiveFailures > 0 else { return 0 }
        return min(Self.firstRetryInterval * pow(2, Double(consecutiveFailures - 1)), Self.maxRetryInterval)
    }

    private func download(to file: URL) async throws {
        var request = URLRequest(url: url)
        request.setValue(OGNAPI.userAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw TrailRouteAPIError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw TrailRouteAPIError.serverError("HTTP \(http.statusCode)")
        }
        _ = try Self.parse(data, registrationPrefix: registrationPrefix) // don't replace a good cache with something unparseable
        // Cache only the entries we use (FlarmNet: a few KB instead of ~2 MB).
        let stored = try registrationPrefix.map { try Self.keepRegistrations(data, prefix: $0) } ?? data
        try stored.write(to: file, options: .atomic)
    }

    /// The same DDB JSON with only the entries whose registration starts with `prefix`.
    static func keepRegistrations(_ data: Data, prefix: String) throws -> Data {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let devices = root["devices"] as? [[String: Any]] else {
            throw TrailRouteAPIError.invalidResponse
        }
        let kept = devices.filter {
            (($0["registration"] as? String) ?? "").trimmingCharacters(in: .whitespaces).hasPrefix(prefix)
        }
        return try JSONSerialization.data(withJSONObject: ["devices": kept])
    }

    static func parse(_ data: Data, registrationPrefix: String? = nil) throws -> [String: OGNDevice] {
        let decoded = try JSONDecoder().decode(DDBResponse.self, from: data)
        var result: [String: OGNDevice] = [:]
        for entry in decoded.devices {
            if let registrationPrefix, !entry.registration.hasPrefix(registrationPrefix) { continue }
            result[entry.deviceID.uppercased()] = OGNDevice(
                registration: entry.registration.isEmpty ? nil : entry.registration,
                competitionID: entry.cn.isEmpty ? nil : entry.cn,
                isTracked: entry.tracked != "N",
                isIdentified: entry.identified != "N"
            )
        }
        return result
    }

    private struct DDBResponse: Decodable {
        let devices: [Entry]
    }

    private struct Entry: Decodable {
        let deviceID: String
        let registration: String
        let cn: String
        let tracked: String
        let identified: String

        enum CodingKeys: String, CodingKey {
            case deviceID = "device_id"
            case registration, cn, tracked, identified
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            deviceID = try c.decodeLenientString(forKey: .deviceID)
            registration = try c.decodeLenientString(forKey: .registration).trimmingCharacters(in: .whitespaces)
            cn = try c.decodeLenientString(forKey: .cn).trimmingCharacters(in: .whitespaces)
            tracked = try c.decodeLenientString(forKey: .tracked)
            identified = try c.decodeLenientString(forKey: .identified)
        }
    }
}
