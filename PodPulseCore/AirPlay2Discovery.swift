import Darwin
import Foundation

/// Discovers AirPlay 2 speakers (HomePod 2nd gen, HomePod mini, Apple TV, etc.) via Bonjour (`_airplay._tcp.`)
/// and automatically groups Stereo Pairs by `gid` + `c` (Left=1, Right=2), or by matching pair names (`X` + `X (2)`).
public final class AirPlay2Discovery: NSObject, ObservableObject, NetServiceBrowserDelegate, NetServiceDelegate {
    @Published public private(set) var speakers: [AirPlaySpeaker] = []
    @Published public private(set) var stereoPairs: [AirPlayStereoPair] = []
    @Published public private(set) var isScanning: Bool = false

    private let browser = NetServiceBrowser()
    private var resolvingServices: Set<NetService> = []
    private var discoveredMap: [String: AirPlaySpeaker] = [:]
    private var txtCache: [String: [String: String]] = [:]

    public override init() {
        super.init()
        browser.delegate = self
    }

    public func startScanning() {
        DispatchQueue.main.async {
            self.stopScanning()
            self.discoveredMap.removeAll()
            self.txtCache.removeAll()
            self.speakers = []
            self.stereoPairs = []
            self.isScanning = true
            self.browser.searchForServices(ofType: "_airplay._tcp.", inDomain: "local.")
        }
    }

    public func stopScanning() {
        browser.stop()
        for svc in resolvingServices {
            svc.stopMonitoring()
            svc.stop()
        }
        resolvingServices.removeAll()
        DispatchQueue.main.async {
            self.isScanning = false
        }
    }

    public func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        resolvingServices.insert(service)
        service.delegate = self
        service.startMonitoring()
        service.resolve(withTimeout: 5.0)
    }

    public func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        service.stopMonitoring()
        resolvingServices.remove(service)
        discoveredMap.removeValue(forKey: service.name)
        txtCache.removeValue(forKey: service.name)
        publishSorted()
    }

    public func netServiceDidResolveAddress(_ sender: NetService) {
        if let txtData = sender.txtRecordData(), !txtData.isEmpty {
            txtCache[sender.name] = Self.parseTXTRecord(txtData)
        }
        upsertSpeaker(from: sender)
    }

    public func netService(_ sender: NetService, didUpdateTXTRecord data: Data) {
        txtCache[sender.name] = Self.parseTXTRecord(data)
        upsertSpeaker(from: sender)
    }

    private func upsertSpeaker(from sender: NetService) {
        let host: String
        if let resolved = Self.extractIPAddress(from: sender.addresses ?? []) {
            host = resolved
        } else if let existing = discoveredMap[sender.name] {
            host = existing.host
        } else {
            return
        }

        let port = sender.port > 0 ? UInt16(sender.port) : (discoveredMap[sender.name]?.port ?? 7000)
        let txtDict = txtCache[sender.name] ?? Self.parseTXTRecord(sender.txtRecordData())

        let model = txtDict["model"] ?? discoveredMap[sender.name]?.modelIdentifier ?? ""
        let deviceID = txtDict["deviceid"] ?? discoveredMap[sender.name]?.deviceID ?? ""
        let gid = txtDict["gid"] ?? txtDict["pgid"] ?? discoveredMap[sender.name]?.groupID ?? ""
        let gpn = txtDict["gpn"] ?? discoveredMap[sender.name]?.groupName ?? ""
        let channel = Int(txtDict["c"] ?? "") ?? discoveredMap[sender.name]?.stereoChannel ?? 0
        let hasGroupID = !gid.isEmpty || (txtDict["gcgl"] == "1")

        let speaker = AirPlaySpeaker(
            name: sender.name,
            host: host,
            port: port,
            modelIdentifier: model,
            deviceID: deviceID,
            isStereoPairMember: hasGroupID,
            groupID: gid,
            groupName: gpn,
            stereoChannel: channel,
            isManual: false
        )
        discoveredMap[sender.name] = speaker
        publishSorted()
    }

    private func publishSorted() {
        let sorted = discoveredMap.values.sorted { a, b in
            if a.isHomePod2 != b.isHomePod2 { return a.isHomePod2 }
            if a.isHomePod != b.isHomePod { return a.isHomePod }
            if a.stereoChannel != b.stereoChannel { return a.stereoChannel < b.stereoChannel }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }

        var pairs: [AirPlayStereoPair] = []
        var pairedSpeakerIDs: Set<String> = []

        // 1. Primary detection: group by Bonjour `gid` (works for all HomePod Stereo Pairs!)
        var byGID: [String: [AirPlaySpeaker]] = [:]
        for spk in sorted where !spk.groupID.isEmpty {
            byGID[spk.groupID, default: []].append(spk)
        }
        for (gid, members) in byGID where members.count >= 2 {
            let leftMember = members.first(where: { $0.stereoChannel == 1 }) ?? members[0]
            let rightMember = members.first(where: { $0.id != leftMember.id && $0.stereoChannel == 2 })
                ?? members.first(where: { $0.id != leftMember.id })!
            let pairName = !leftMember.groupName.isEmpty ? leftMember.groupName : Self.normalizedBaseName(leftMember.name)
            pairs.append(AirPlayStereoPair(name: pairName, groupID: gid, left: leftMember, right: rightMember))
            pairedSpeakerIDs.insert(leftMember.id)
            pairedSpeakerIDs.insert(rightMember.id)
        }

        // 2. Fallback detection: if TXT `gid` hasn't arrived yet, group matching names like "Living Room" & "Living Room (2)"
        let unpaired = sorted.filter { !pairedSpeakerIDs.contains($0.id) }
        var byBaseName: [String: [AirPlaySpeaker]] = [:]
        for spk in unpaired {
            let base = Self.normalizedBaseName(spk.name)
            if !base.isEmpty {
                byBaseName[base, default: []].append(spk)
            }
        }
        for (baseName, members) in byBaseName where members.count >= 2 {
            let leftMember = members.first(where: { $0.stereoChannel == 1 || $0.name.contains("(2)") }) ?? members[0]
            let rightMember = members.first(where: { $0.id != leftMember.id })!
            pairs.append(AirPlayStereoPair(name: baseName, groupID: "name:\(baseName)", left: leftMember, right: rightMember))
            pairedSpeakerIDs.insert(leftMember.id)
            pairedSpeakerIDs.insert(rightMember.id)
        }

        // 3. If still no auto pair, but >= 2 HomePods exist on LAN, offer a 1-tap virtual pair of the first two HomePods!
        if pairs.isEmpty {
            let homePods = sorted.filter { $0.isHomePod }
            if homePods.count >= 2 {
                let leftMember = homePods.first(where: { $0.stereoChannel == 1 }) ?? homePods[0]
                let rightMember = homePods.first(where: { $0.id != leftMember.id })!
                pairs.append(AirPlayStereoPair(
                    name: "\(Self.normalizedBaseName(leftMember.name)) 双机立体声",
                    groupID: "auto-homepods",
                    left: leftMember,
                    right: rightMember
                ))
            }
        }

        pairs.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        DispatchQueue.main.async {
            self.speakers = sorted
            self.stereoPairs = pairs
        }
    }

    /// Strips trailing " (2)" suffixes so "Living Room" and "Living Room (2)" share base name "Living Room".
    private static func normalizedBaseName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = trimmed.range(of: #"\s*\(\d+\)$"#, options: .regularExpression) {
            return String(trimmed[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
        }
        return trimmed
    }

    private static func parseTXTRecord(_ data: Data?) -> [String: String] {
        guard let data else { return [:] }
        let raw = NetService.dictionary(fromTXTRecord: data)
        var out: [String: String] = [:]
        for (k, v) in raw {
            if let s = String(data: v, encoding: .utf8) {
                out[k.lowercased()] = s
            }
        }
        return out
    }

    private static func extractIPAddress(from addresses: [Data]) -> String? {
        var ipv6Fallback: String?
        for data in addresses {
            let ip: (String, Int32)? = data.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return nil }
                let sa = base.assumingMemoryBound(to: sockaddr.self)
                let family = Int32(sa.pointee.sa_family)
                var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let res = getnameinfo(sa, socklen_t(data.count), &hostBuf, socklen_t(hostBuf.count), nil, 0, NI_NUMERICHOST)
                guard res == 0 else { return nil }
                let str = String(cString: hostBuf)
                return (str, family)
            }
            if let (addr, family) = ip {
                if family == AF_INET {
                    return addr
                } else if family == AF_INET6 && ipv6Fallback == nil && !addr.hasPrefix("fe80") {
                    ipv6Fallback = addr
                }
            }
        }
        return ipv6Fallback
    }
}
