import Foundation

/// After a failed PUT, compare edits with the preferences this Mac last adopted.
/// A newer copy of this device on the server means the previous PUT did commit.
public struct CloudPendingPreferences: Equatable, Codable, Sendable {
    let deviceRevision: String
    let baseline: CloudSyncedSettings
    /// Local receipt for an initial PUT, even when the account was empty.
    /// This never goes into the snapshot sent to the Worker.
    let initialUploadAtMs: Int64?
    private var beforeApplying: CloudSyncedSettings?

    init(deviceRevision: String, baseline: CloudSyncedSettings, initialUploadAtMs: Int64? = nil) {
        self.deviceRevision = deviceRevision
        self.baseline = baseline
        self.initialUploadAtMs = initialUploadAtMs
    }

    /// The preferences file and the login file cannot be replaced atomically.
    /// Only remember the old value of fields the cloud is about to replace.
    /// For intentionally retained edits, keep comparing against the cloud.
    public func preparingToApply(_ selected: CloudSyncedSettings, over local: CloudSyncedSettings) -> Self {
        var staged = self
        staged.beforeApplying = baseline.merging(remote: local, since: selected)
        return staged
    }

    fileprivate func recovering(_ local: CloudSyncedSettings) -> CloudSyncedSettings {
        guard let beforeApplying else { return local }
        return local.merging(remote: baseline, since: beforeApplying)
    }
}

/// A device uploads only the rows read from its own ledger. Other devices' daily
/// buckets are a separate view, replaced on each pull, never imported into SQLite.
public struct CloudSyncPlan: Sendable {
    public let upload: CloudSyncSnapshot?
    /// The Worker compares this revision atomically with the account's latest write.
    public let revision: String
    public let settings: CloudSyncedSettings
    public let pendingPreferences: CloudPendingPreferences
    public let otherDevices: [CloudUsageDay]
    public let deviceCount: Int
    public let remoteTokens: Int64
    public static let historyDays = 730

    public static func make(path: String, deviceID: String, settings: CloudSyncedSettings,
                            records: [CloudSyncRemoteRecord], newLogin: Bool,
                            now: Date = Date(), pending: CloudPendingPreferences? = nil) throws -> Self {
        let calendar = Calendar(identifier: .gregorian)
        let today = calendar.startOfDay(for: now)
        guard let first = calendar.date(byAdding: .day, value: 1 - historyDays, to: today) else {
            throw CloudAccountError.malformedResponse
        }
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let days = try UsageStore(path: path).cloudUsageSnapshot(
            sinceMs: Int64(first.timeIntervalSince1970 * 1000), beforeMs: nowMs + 1)
        let local = CloudSyncSnapshot(deviceID: deviceID, updatedAtMs: nowMs, settings: settings, usage: days)
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.calendar = calendar
        format.timeZone = calendar.timeZone
        format.dateFormat = "yyyy-MM-dd"
        return try Self(local: local, records: records, newLogin: newLogin,
                        range: format.string(from: first)...format.string(from: today), pending: pending)
    }

    init(local: CloudSyncSnapshot, records: [CloudSyncRemoteRecord],
         newLogin: Bool, range: ClosedRange<String>, pending: CloudPendingPreferences? = nil) throws {
        // The Worker emits a canonical UTC ISO timestamp, independent of device clock skew.
        let devices = Dictionary(records.map { ($0.deviceID, $0) }, uniquingKeysWith: {
            $0.updatedAt > $1.updatedAt ? $0 : $1
        })
        let previous = devices[local.deviceID]?.snapshot
        let latest = devices.values.max {
            ($0.updatedAt, $0.deviceID) < ($1.updatedAt, $1.deviceID)
        }
        revision = latest?.updatedAt ?? "empty"
        deviceCount = devices.count + (previous == nil ? 1 : 0)
        let remote = latest?.snapshot.settings ?? local.settings
        let ownRevision = devices[local.deviceID]?.updatedAt ?? "empty"
        if let pending, pending.deviceRevision == ownRevision {
            settings = pending.recovering(local.settings).merging(remote: remote, since: pending.baseline)
        } else if let previous, !newLogin || pending?.initialUploadAtMs == previous.updatedAtMs {
            // The server can commit the first PUT even when its response is lost.
            // An unrelated snapshot on this Mac must not override first-login policy.
            settings = local.settings.merging(remote: remote, since: previous.settings)
        } else {
            settings = remote
        }
        var outbound = local
        outbound.settings = settings
        if previous?.updatedAtMs == local.updatedAtMs { outbound.updatedAtMs += 1 }
        upload = previous?.usage == local.usage && previous?.settings == settings ? nil : outbound
        pendingPreferences = CloudPendingPreferences(deviceRevision: ownRevision, baseline: remote,
                                                     initialUploadAtMs: newLogin ? upload?.updatedAtMs : nil)

        var daily: [String: CloudUsageDay] = [:]
        var total: Int64 = 0
        for record in devices.values.sorted(by: { $0.deviceID < $1.deviceID }) where record.deviceID != local.deviceID {
            for row in record.snapshot.usage where range.contains(row.day) {
                let (sum, overflow) = total.addingReportingOverflow(row.tokens)
                guard !overflow, row.tokens >= 0 else {
                    throw CloudAccountError.malformedResponse
                }
                total = sum
                if var item = daily[row.id] {
                    item.tokens += row.tokens
                    // 只累加当前设备上报的完整费用。出现缺价后，小计不能再变回合计。
                    if let price = row.cost {
                        let subtotal = (item.knownCost ?? 0) + price
                        guard subtotal.isFinite else { throw CloudAccountError.malformedResponse }
                        if item.cost != nil {
                            item.cost = subtotal
                        } else {
                            item.partialCost = subtotal
                        }
                    } else {
                        item.partialCost = item.knownCost
                        item.cost = nil
                    }
                    daily[row.id] = item
                } else {
                    daily[row.id] = row
                }
            }
        }
        remoteTokens = total
        otherDevices = daily.values.sorted { ($0.day, $0.tool) < ($1.day, $1.tool) }
    }
}

extension CloudSyncedSettings {
    /// Fields edited here since our previous snapshot win. Unchanged fields follow
    /// the latest cloud settings, even when the local usage has changed.
    public func merging(remote: Self, since baseline: Self) -> Self {
        var result = self
        func merge<Value: Equatable>(_ key: WritableKeyPath<Self, Value>) {
            if self[keyPath: key] == baseline[keyPath: key] {
                result[keyPath: key] = remote[keyPath: key]
            }
        }
        merge(\.unitYi)
        merge(\.menubarProvider)
        merge(\.menubarCompact)
        merge(\.menubarStyle)
        merge(\.terminalApp)
        merge(\.scanInterval)
        merge(\.priceSyncEnabled)
        merge(\.updateBeta)
        merge(\.overviewQuotaPosition)
        merge(\.language)
        return result
    }
}
