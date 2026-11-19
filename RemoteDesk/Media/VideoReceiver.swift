import Foundation

/// UDP video path: SRTP → access-unit grouping → HEVC depacketization → decoder.
///
/// The Mac sends one consecutive-SSRC group per stream (one SSRC per tile). After a resize it starts
/// a new group with fresh in-band parameter sets, so we follow whichever group is carrying the most
/// packets and rebuild the decoder whenever the VPS/SPS/PPS change.
final class VideoReceiver: @unchecked Sendable {
    private let srtp: SRTPDecryptor
    private let decoder: HEVCDecoder
    private var tilesPerGroup: Int
    private let queue = DispatchQueue(label: "remotedesk.video", qos: .userInteractive)
    private let requestKeyframe: (UInt32) -> Void

    // Access units under assembly: (ssrc, timestamp) → packets
    private var pending: [UInt64: [(seq: UInt16, marker: Bool, payload: Data)]] = [:]
    private var pendingAge: [UInt64: Date] = [:]

    // Group selection
    private var windowCounts: [UInt32: Int] = [:]
    private var windowStart = Date()
    private var activeGroup: [UInt32] = []
    private var challenger: [UInt32] = []
    private var challengerWins = 0
    private var firstPacketTime: Date?
    private var lastMarkerSeq: [UInt32: UInt16] = [:]
    // Sequence numbers of non-media packets per SSRC (padding-only, or another payload type such as FEC
    // sharing the video sequence space): a seq gap between access units only counts as loss if it isn't
    // fully explained by these.
    private var paddingSeqs: [UInt32: Set<UInt16>] = [:]
    // Payload type carrying video on each SSRC, learned from marker packets.
    private var videoPT: [UInt32: UInt8] = [:]
    private var packetsPerPT: [UInt8: Int] = [:]
    private var keyframeRequests = 0
    private var irapsReceived = 0
    // Completed access units (marker seen) in arrival order, across all tiles. The tiles of one stream
    // reference each other, so they must reach the decoder in the order the Mac sent them; an access unit
    // with holes waits briefly for reordered packets, and everything behind it waits too.
    private var readyOrder: [(key: UInt64, deadline: DispatchTime)] = []
    private var drainScheduled = false
    // Tiles whose reference chain is broken (lost packets, decode errors, dead decoder). Until each one
    // gets a refresh we keep asking for keyframes: a single request can be lost or rate-limited away,
    // and the Mac never sends one on its own, so the picture would stay frozen.
    private var brokenTiles: Set<Int> = []
    private var refreshRetryScheduled = false

    // Diagnostics
    private var datagrams = 0
    private var srtpFailures = 0
    private var totalPerSSRC: [UInt32: Int] = [:]
    private var nalTypesPerSSRC: [UInt32: Set<UInt8>] = [:]
    private var accessUnits = 0
    private var droppedIncomplete = 0
    private var heldUntilAdoption: [UInt64] = []

    // Parameter sets (latest seen on the active group)
    private var vps: Data?
    private var sps: Data?
    private var pps: [Int: Data] = [:]
    private var lastKeyframeRequest = Date.distantPast

    private(set) var packetsReceived = 0
    private(set) var lastPacketTime: Date?
    private(set) var hasParameterSets = false
    var onFirstParameterSets: (() -> Void)?

    init(srtp: SRTPDecryptor, decoder: HEVCDecoder, tilesPerGroup: Int, requestKeyframe: @escaping (UInt32) -> Void) {
        self.srtp = srtp
        self.decoder = decoder
        self.tilesPerGroup = max(1, tilesPerGroup)
        self.requestKeyframe = requestKeyframe
    }

    /// The Mac's answer says how many tiles (SSRCs) make up one stream.
    func setTileCount(_ n: Int) { queue.async { self.tilesPerGroup = max(1, n) } }

    /// One-line summary of where the video pipeline stands — for logs and error messages.
    func diagnostics() -> String {
        queue.sync {
            let ssrcs = totalPerSSRC.keys.sorted().map { s -> String in
                let types = (nalTypesPerSSRC[s] ?? []).sorted().map(String.init).joined(separator: ",")
                return String(format: "%08x:%ld[%@]", s, totalPerSSRC[s] ?? 0, types)
            }.joined(separator: " ")
            let group = activeGroup.map { String(format: "%08x", $0) }.joined(separator: ",")
            return "udp=\(datagrams) srtpFail=\(srtpFailures) ssrcs={\(ssrcs)} tiles=\(tilesPerGroup) "
                + "active=[\(group)] held=\(heldUntilAdoption.count) AUs=\(accessUnits) incomplete=\(droppedIncomplete) "
                + "vps=\(vps != nil) sps=\(sps != nil) pps=\(pps.count) decoderReady=\(decoder.isReady) "
                + "decoded=\(decoder.decodedFrames) decodeErr=\(decoder.decodeErrors) "
                + "pt=\(packetsPerPT.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: ",")) "
                + "irap=\(irapsReceived) kfReq=\(keyframeRequests)"
        }
    }

    /// Called from the UDP receive thread.
    func ingest(_ datagram: Data) {
        queue.async { self.process(datagram) }
    }

    /// Time since the last authenticated video packet (infinite before the first one).
    func secondsSinceLastPacket(now: Date = Date()) -> TimeInterval {
        queue.sync { lastPacketTime.map { now.timeIntervalSince($0) } ?? .infinity }
    }

    /// SSRCs of the active group, ordered by tile index.
    var activeSSRCs: [UInt32] { queue.sync { activeGroup } }

    func stats() -> [(ssrc: UInt32, roc: UInt32, maxSeq: UInt16)] {
        queue.sync {
            activeGroup.compactMap { s in srtp.stats(for: s).map { (s, $0.roc, $0.maxSeq) } }
        }
    }

    /// Asks for an IDR on every tile of the active group (rate-limited so the refresh can arrive first).
    func requestKeyframes(force: Bool = false) {
        queue.async {
            guard force || Date().timeIntervalSince(self.lastKeyframeRequest) > 1.0 else { return }
            self.lastKeyframeRequest = Date()
            self.keyframeRequests += 1
            NSLog("RemoteDesk: requesting keyframe (%@)", force ? "forced" : "after loss")
            for s in self.activeGroup { self.requestKeyframe(s) }
        }
    }

    /// Called by the decoder when a picture fails to decode (any thread).
    func decodeFailed(tile: Int) {
        queue.async { self.markBroken(tile) }
    }

    // MARK: - Pipeline (on `queue`)

    private func markBroken(_ tile: Int) {
        brokenTiles.insert(tile)
        requestKeyframes()
        scheduleRefreshRetry()
    }

    /// Re-requests keyframes while any tile is still waiting for a refresh — also on a static screen,
    /// where no further access units would arrive to trigger a request.
    private func scheduleRefreshRetry() {
        guard !refreshRetryScheduled else { return }
        refreshRetryScheduled = true
        queue.asyncAfter(deadline: .now() + 1.1) { [weak self] in
            guard let self else { return }
            self.refreshRetryScheduled = false
            guard !self.brokenTiles.isEmpty, !self.activeGroup.isEmpty else { return }
            self.requestKeyframes()
            self.scheduleRefreshRetry()
        }
    }

    private func process(_ datagram: Data) {
        datagrams += 1
        guard datagram.count > 12 else { return }
        let b1 = datagram.u8(at: 1)
        if (200 ... 207).contains(b1) { return }      // RTCP muxed on this port
        guard let pkt = srtp.decrypt(datagram) else { srtpFailures += 1; return }
        packetsReceived += 1
        totalPerSSRC[pkt.ssrc, default: 0] += 1
        lastPacketTime = Date()
        windowCounts[pkt.ssrc, default: 0] += 1
        updateGroupSelection()

        packetsPerPT[pkt.payloadType, default: 0] += 1
        if pkt.marker, videoPT[pkt.ssrc] == nil, !pkt.payload.isEmpty { videoPT[pkt.ssrc] = pkt.payloadType }
        // Padding-only and non-video packets (e.g. FEC) carry no picture data; they only occupy a sequence number.
        let isVideo = videoPT[pkt.ssrc].map { $0 == pkt.payloadType } ?? true
        guard !pkt.payload.isEmpty, isVideo else {
            paddingSeqs[pkt.ssrc, default: []].insert(pkt.seq)
            if paddingSeqs[pkt.ssrc]!.count > 4096 { paddingSeqs[pkt.ssrc] = [pkt.seq] }
            return
        }

        let key = UInt64(pkt.ssrc) << 32 | UInt64(pkt.timestamp)
        if pending[key] == nil { pendingAge[key] = Date() }
        pending[key, default: []].append((pkt.seq, pkt.marker, pkt.payload))
        if pkt.marker {
            if activeGroup.isEmpty {
                // Hold the session-start burst (parameter sets + first IDR) until we know which group to follow.
                if !heldUntilAdoption.contains(key) { heldUntilAdoption.append(key) }
            } else if !readyOrder.contains(where: { $0.key == key }) {
                readyOrder.append((key, .now() + 0.03))
            }
        }
        if !readyOrder.isEmpty { drainReady() }

        if packetsReceived % 64 == 0 { evictStale() }
    }

    /// Flushes ready access units from the head of the queue, in order. A head with missing packets
    /// holds the queue until its stragglers arrive or its deadline passes.
    private func drainReady() {
        while let head = readyOrder.first {
            guard let packets = pending[head.key] else { readyOrder.removeFirst(); continue }
            let ssrc = UInt32(truncatingIfNeeded: head.key >> 32)
            if missing(in: packets, ssrc: ssrc) != (0, 0), DispatchTime.now() < head.deadline {
                if !drainScheduled {
                    drainScheduled = true
                    queue.asyncAfter(deadline: head.deadline) { [weak self] in
                        self?.drainScheduled = false
                        self?.drainReady()
                    }
                }
                return
            }
            readyOrder.removeFirst()
            flush(head.key)
        }
    }

    private func flush(_ key: UInt64) {
        let ssrc = UInt32(truncatingIfNeeded: key >> 32)
        guard let packets = pending.removeValue(forKey: key) else { return }
        pendingAge.removeValue(forKey: key)
        let ordered = Self.sequenceOrdered(packets)
        let nalus = HEVC.reassemble(ordered.map(\.payload))
        for n in nalus where !n.isEmpty { nalTypesPerSSRC[ssrc, default: []].insert(HEVC.type(n)) }
        guard let tile = activeGroup.firstIndex(of: ssrc) else { return }
        accessUnits += 1

        let lost = missing(in: ordered, ssrc: ssrc)
        let complete = lost == (0, 0)
        if let prev = lastMarkerSeq[ssrc], let last = ordered.last {
            // Forget padding sequence numbers this access unit has accounted for.
            let span = Int(last.seq &- prev)
            if span <= 4096 { for i in 1 ... max(span, 1) { paddingSeqs[ssrc]?.remove(prev &+ UInt16(i)) } }
        }
        if let last = ordered.last { lastMarkerSeq[ssrc] = last.seq }
        if !complete {
            NSLog("RemoteDesk: incomplete access unit on %08x (seq %d…%d): %d missing inside, %d missing before",
                  ssrc, Int(ordered.first?.seq ?? 0), Int(ordered.last?.seq ?? 0), lost.inside, lost.before)
        }

        var vcl: [Data] = []
        var sawParams = false
        var sawIRAP = false
        for n in nalus where n.count >= 2 {
            let t = HEVC.type(n)
            switch t {
            case HEVC.vps: vps = n; sawParams = true
            case HEVC.sps: sps = n; sawParams = true
            case HEVC.pps: pps[HEVC.ppsID(n)] = n; sawParams = true
            case 0 ..< 32:
                vcl.append(n)
                if HEVC.isIRAP(t) { sawIRAP = true }
            default: break
            }
        }
        if sawParams, let vps, let sps, !pps.isEmpty {
            do {
                try decoder.setParameterSets(vps: vps, sps: sps, pps: pps.keys.sorted().compactMap { pps[$0] })
                if !hasParameterSets {
                    hasParameterSets = true
                    onFirstParameterSets?()
                }
            } catch {
                NSLog("RemoteDesk: decoder setup failed: \(error)")
            }
        }
        guard !vcl.isEmpty else { return }
        guard decoder.isReady else {
            // The decoder was torn down (invalid session) and needs fresh parameter sets, which only
            // come with a refresh.
            if hasParameterSets { markBroken(tile) }
            return
        }
        // Only tile 0 carries IRAP pictures; the other tiles refresh with a P-picture that arrives with
        // in-band parameter sets. Either one restarts the reference chain, so loss *before* it doesn't
        // matter — dropping it would just trigger another refresh request, and another blocky keyframe.
        let isRefresh = sawIRAP || sawParams
        if isRefresh {
            irapsReceived += 1
            NSLog("RemoteDesk: refresh on tile %d (%d bytes)", tile, vcl.reduce(0) { $0 + $1.count })
        }
        if (lost.inside > 0 && !sawIRAP) || (lost.before > 0 && !isRefresh) {
            // A lost fragment corrupts this picture and everything referencing it: ask for a refresh.
            droppedIncomplete += 1
            markBroken(tile)
            return
        }
        // A refresh restarts the chain; if it fails to decode, the error callback marks the tile again.
        if isRefresh { brokenTiles.remove(tile) }
        decoder.decode(nalus: vcl, tile: tile)
    }

    /// Packets missing inside an access unit, and between it and the previous marker (a whole lost
    /// access unit also breaks the reference chain). Padding packets in between don't count as loss.
    private func missing(in packets: [(seq: UInt16, marker: Bool, payload: Data)], ssrc: UInt32) -> (inside: Int, before: Int) {
        let ordered = Self.sequenceOrdered(packets)
        var inside = 0
        for i in 1 ..< max(ordered.count, 1) { inside += Int(ordered[i].seq &- ordered[i - 1].seq) - 1 }
        var before = 0
        if let prev = lastMarkerSeq[ssrc], let first = ordered.first, first.seq != prev &+ 1 {
            let gap = Int(first.seq &- prev &- 1)
            if gap > 1024 {
                before = gap
            } else {
                let padding = paddingSeqs[ssrc] ?? []
                before = (0 ..< gap).filter { !padding.contains(prev &+ 1 &+ UInt16($0)) }.count
            }
        }
        return (inside, before)
    }

    private static func sequenceOrdered(_ g: [(seq: UInt16, marker: Bool, payload: Data)]) -> [(seq: UInt16, marker: Bool, payload: Data)] {
        var seen = Set<UInt16>()
        let unique = g.filter { seen.insert($0.seq).inserted }
        let sorted = unique.sorted { $0.seq < $1.seq }
        guard let first = sorted.first, let last = sorted.last, Int(last.seq) - Int(first.seq) > 0x8000 else { return sorted }
        // Sequence wrapped inside this AU: rotate so the run starts after the largest gap.
        var gapIndex = 0, gap = 0
        for i in 0 ..< sorted.count {
            let d = Int(sorted[(i + 1) % sorted.count].seq &- sorted[i].seq)
            if d > gap { gap = d; gapIndex = i }
        }
        let start = (gapIndex + 1) % sorted.count
        return Array(sorted[start...] + sorted[..<start])
    }

    private func evictStale() {
        guard !activeGroup.isEmpty else { return }
        let cutoff = Date().addingTimeInterval(-1.0)
        for (k, t) in pendingAge where t < cutoff {
            pending.removeValue(forKey: k)
            pendingAge.removeValue(forKey: k)
        }
    }

    /// Every 500 ms, pick the consecutive-SSRC group with the most packets. A different group must win
    /// two windows in a row (or the current one must go silent) before we switch — avoids ping-pong.
    private func updateGroupSelection() {
        let now = Date()
        if activeGroup.isEmpty {
            if firstPacketTime == nil {
                firstPacketTime = now
                // The start burst may be all we get on a static screen: make sure adoption runs anyway.
                queue.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.updateGroupSelection() }
            }
            guard let best = bestGroup() else { return }
            // Wait briefly so every tile's SSRC (and any second quality tier) has shown up.
            let settled = now.timeIntervalSince(firstPacketTime!) >= 0.25
            if settled || (tilesPerGroup > 1 && best.count == tilesPerGroup) {
                adopt(best)
                let held = heldUntilAdoption
                heldUntilAdoption.removeAll()
                for k in held { flush(k) }
            }
            return
        }
        guard now.timeIntervalSince(windowStart) >= 0.5 else { return }
        defer { windowCounts.removeAll(keepingCapacity: true); windowStart = now }
        guard let best = bestGroup(), best != activeGroup else { challengerWins = 0; return }
        // A silent active group is normal on a static screen, so even then the challenger must win
        // two windows in a row — each switch forces a keyframe, which shows up as a blocky refresh.
        if best == challenger { challengerWins += 1 } else { challenger = best; challengerWins = 1 }
        if challengerWins >= 2 { adopt(best) }
    }

    private func bestGroup() -> [UInt32]? {
        // Build groups from every SSRC seen so far, and score them by this window's traffic. On a static
        // screen only some tiles send in a given window; grouping just those would make a partial group
        // (e.g. tile 0 alone) look like a new stream and trigger a switch + forced keyframe.
        let ssrcs = totalPerSSRC.keys.sorted()
        guard let first = ssrcs.first, !windowCounts.isEmpty else { return nil }
        var groups: [[UInt32]] = [[first]]
        for s in ssrcs.dropFirst() {
            if let last = groups[groups.count - 1].last, s &- last == 1, groups[groups.count - 1].count < tilesPerGroup {
                groups[groups.count - 1].append(s)
            } else {
                groups.append([s])
            }
        }
        return groups.filter { $0.contains { windowCounts[$0, default: 0] > 0 } }.max { a, b in
            a.reduce(0) { $0 + windowCounts[$1, default: 0] } < b.reduce(0) { $0 + windowCounts[$1, default: 0] }
        }
    }

    private func adopt(_ group: [UInt32]) {
        let isSwitch = !activeGroup.isEmpty
        activeGroup = group
        challenger = []
        challengerWins = 0
        srtp.forget(except: Set(group))
        brokenTiles.removeAll()
        if isSwitch {
            NSLog("RemoteDesk: following new video SSRC group \(group.map { String(format: "%08x", $0) })")
            requestKeyframes(force: true)
        }
    }
}
