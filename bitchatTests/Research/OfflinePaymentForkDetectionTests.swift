import Foundation
import Testing
@testable import bitchat

// Research sketch, not product code.
//
// Question: in a bonded offline-payment scheme, a payer can only overspend by
// forking their hash-chained spend log, handing different victims different
// "payment #n" assertions. Each victim gossips the assertion it received; any
// node that holds two conflicting assertions can extract the payer's key, and
// a victim that sees a conflict knows not to hand over the goods. How long
// does that take on bitchat's mesh?
//
// The model is a discrete-event simulation with a virtual clock. It reuses
// the production relay policy rather than reimplementing it:
//   - `RelayController.decide` for TTL clamps and per-degree relay jitter
//   - `BLEReceivePipeline.shouldCancelScheduledRelayForDuplicate` for
//     dense-graph relay cancellation
// and mirrors these engine behaviours:
//   - origin TTL `TransportConfig.messageTTLDefault`
//   - gossip sync every `TransportConfig.syncMessageIntervalSeconds`, plus a
//     first sync 5 s after a link comes up (`scheduleInitialSyncToPeer`)
//   - sync responses arrive at TTL 0, so a message learned through sync is
//     never re-flooded (`reFloodsSyncedAssertions` models changing that)
//
// Assumptions (not taken from the code):
//   - a spend assertion is relayed and synced like a public broadcast
//   - per-hop BLE latency is uniform in `linkLatencyMs` (default 15-50 ms)
//   - loss is independent per delivery
//   - links do not saturate; airtime and backpressure are not modelled

// MARK: - Deterministic randomness

/// Seeded generator so topologies, latency, and loss replay exactly. Relay
/// jitter comes from `RelayController`'s own `Int.random`, so timings vary
/// slightly between runs; the tests assert bounds, not exact values.
private struct ForkSimRNG: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

// MARK: - Topologies

private struct ForkSimTopology {
    var neighbors: [Set<Int>]

    var count: Int { neighbors.count }

    var isConnected: Bool {
        hops(from: 0).allSatisfy { $0 != nil }
    }

    /// Breadth-first hop counts from `source`; `nil` where unreachable.
    func hops(from source: Int) -> [Int?] {
        var distance = [Int?](repeating: nil, count: count)
        distance[source] = 0
        var frontier = [source]
        while !frontier.isEmpty {
            var next: [Int] = []
            for node in frontier {
                for peer in neighbors[node] where distance[peer] == nil {
                    distance[peer] = (distance[node] ?? 0) + 1
                    next.append(peer)
                }
            }
            frontier = next
        }
        return distance
    }

    static func line(_ count: Int) -> ForkSimTopology {
        var neighbors = [Set<Int>](repeating: [], count: count)
        for node in 0..<(count - 1) {
            neighbors[node].insert(node + 1)
            neighbors[node + 1].insert(node)
        }
        return ForkSimTopology(neighbors: neighbors)
    }

    /// Phones scattered uniformly over a square. Links form between phones
    /// within radio range, shortest first, until either end reaches
    /// `maxDegree` (iOS caps concurrent BLE links). Regenerates until the
    /// crowd is connected, so every trial is one mesh.
    static func crowd(
        count: Int,
        sideMeters: Double,
        rangeMeters: Double,
        maxDegree: Int,
        rng: inout ForkSimRNG
    ) -> ForkSimTopology {
        for _ in 0..<1_000 {
            let points = (0..<count).map { _ in
                (
                    x: Double.random(in: 0..<sideMeters, using: &rng),
                    y: Double.random(in: 0..<sideMeters, using: &rng)
                )
            }
            var pairs: [(distance: Double, a: Int, b: Int)] = []
            for a in 0..<count {
                for b in (a + 1)..<count {
                    let dx = points[a].x - points[b].x
                    let dy = points[a].y - points[b].y
                    let distance = (dx * dx + dy * dy).squareRoot()
                    if distance <= rangeMeters {
                        pairs.append((distance, a, b))
                    }
                }
            }
            pairs.sort { $0.distance < $1.distance }
            var neighbors = [Set<Int>](repeating: [], count: count)
            for pair in pairs where neighbors[pair.a].count < maxDegree && neighbors[pair.b].count < maxDegree {
                neighbors[pair.a].insert(pair.b)
                neighbors[pair.b].insert(pair.a)
            }
            let topology = ForkSimTopology(neighbors: neighbors)
            if topology.isConnected {
                return topology
            }
        }
        preconditionFailure("No connected crowd in 1,000 tries; raise the density")
    }

    /// Two meshes side by side with no link between them. Nodes of `second`
    /// are renumbered after `first`'s.
    static func disjoint(_ first: ForkSimTopology, _ second: ForkSimTopology) -> ForkSimTopology {
        let offset = first.count
        let shifted = second.neighbors.map { Set($0.map { $0 + offset }) }
        return ForkSimTopology(neighbors: first.neighbors + shifted)
    }
}

// MARK: - Event queue

/// Min-heap ordered by time, then insertion order, so equal-time events run
/// in the order they were scheduled.
private struct ForkSimQueue<Event> {
    private var heap: [(time: Int, seq: Int, event: Event)] = []
    private var nextSeq = 0

    mutating func push(_ event: Event, at time: Int) {
        heap.append((time, nextSeq, event))
        nextSeq += 1
        var child = heap.count - 1
        while child > 0 {
            let parent = (child - 1) / 2
            guard precedes(child, parent) else { break }
            heap.swapAt(child, parent)
            child = parent
        }
    }

    mutating func pop() -> (time: Int, event: Event)? {
        guard !heap.isEmpty else { return nil }
        heap.swapAt(0, heap.count - 1)
        let top = heap.removeLast()
        var parent = 0
        while true {
            let left = 2 * parent + 1
            let right = left + 1
            var smallest = parent
            if left < heap.count, precedes(left, smallest) { smallest = left }
            if right < heap.count, precedes(right, smallest) { smallest = right }
            if smallest == parent { break }
            heap.swapAt(parent, smallest)
            parent = smallest
        }
        return (top.time, top.event)
    }

    private func precedes(_ i: Int, _ j: Int) -> Bool {
        (heap[i].time, heap[i].seq) < (heap[j].time, heap[j].seq)
    }
}

// MARK: - Simulation

private final class ForkSim {
    struct Config {
        var linkLatencyMs: ClosedRange<Int> = 15...50
        var lossRate: Double = 0
        var originTTL: UInt8 = TransportConfig.messageTTLDefault
        /// `nil` disables gossip sync, isolating the flood.
        var syncIntervalMs: Int? = Int(TransportConfig.syncMessageIntervalSeconds * 1_000)
        var initialSyncDelayMs = 5_000
        /// Production behaviour. `false` models exempting spend assertions
        /// from duplicate cancellation, as fragments and voice frames are.
        var cancelsDuplicateRelays = true
        /// Proposed change: a node that learns an assertion through sync
        /// floods it onward at `originTTL`, instead of holding it until its
        /// neighbours sync with it.
        var reFloodsSyncedAssertions = false
        /// Keep running after every victim is informed, until every node
        /// holds every assertion plus `settleMs`, so `deliveries` measures
        /// the full cost of spreading the fork rather than stopping early.
        var runsToFullCoverage = false
        var settleMs = 2_000
        var horizonMs = 2 * 60 * 60 * 1_000
    }

    /// One branch of the fork: the victim who received it publishes it at
    /// `atMs`. The assertion's ID is the spend's index.
    struct Spend {
        var victim: Int
        var atMs = 0
    }

    struct LinkChange {
        var a: Int
        var b: Int
        var atMs: Int
        var up = true
    }

    struct Outcome {
        /// First moment any node holds two conflicting assertions.
        var firstDetectionMs: Int?
        var firstDetectionViaSync = false
        /// First moment every victim holds an assertion other than its own.
        var victimsInformedMs: Int?
        /// Whether every victim learned of the fork from a flood, with no
        /// help from gossip sync.
        var victimsInformedByFloodAlone = true
        /// First moment every node holds every assertion.
        var fullCoverageMs: Int?
        /// Per-link transmissions: flood sends plus sync responses.
        var deliveries = 0
    }

    private enum Event {
        case originate(node: Int, assertion: Int)
        case receive(node: Int, from: Int, assertion: Int, ttl: UInt8, viaSync: Bool)
        case relayFire(node: Int, assertion: Int, ttl: UInt8)
        case syncRound(node: Int)
        case initialSync(node: Int, peer: Int)
        case link(LinkChange)
    }

    private let config: Config
    private let spends: [Spend]
    private let linkChanges: [LinkChange]
    private var rng: ForkSimRNG
    private var neighbors: [Set<Int>]
    private var known: [Set<Int>]
    private var firstIngress: [Int: Int] = [:]
    private var pendingRelays: Set<Int> = []
    private var informedSpends: Set<Int> = []
    private var coveredPairs = 0
    private var queue = ForkSimQueue<Event>()
    private var now = 0
    private var outcome = Outcome()

    init(
        config: Config = Config(),
        topology: ForkSimTopology,
        spends: [Spend],
        linkChanges: [LinkChange] = [],
        seed: UInt64
    ) {
        self.config = config
        self.spends = spends
        self.linkChanges = linkChanges
        self.rng = ForkSimRNG(seed: seed)
        self.neighbors = topology.neighbors
        self.known = [Set<Int>](repeating: [], count: topology.count)
    }

    func run() -> Outcome {
        for (assertion, spend) in spends.enumerated() {
            queue.push(.originate(node: spend.victim, assertion: assertion), at: spend.atMs)
        }
        for change in linkChanges {
            queue.push(.link(change), at: change.atMs)
        }
        if let interval = config.syncIntervalMs {
            // Each phone runs its sync timer on its own phase.
            for node in neighbors.indices {
                queue.push(.syncRound(node: node), at: Int.random(in: 0..<interval, using: &rng))
            }
        }
        while let next = queue.pop(), next.time <= config.horizonMs {
            if let covered = outcome.fullCoverageMs, next.time > covered + config.settleMs { break }
            now = next.time
            handle(next.event)
            if !config.runsToFullCoverage, outcome.victimsInformedMs != nil { break }
        }
        return outcome
    }

    private func handle(_ event: Event) {
        switch event {
        case let .originate(node, assertion):
            learn(node: node, assertion: assertion, from: node, viaSync: false)
            broadcast(from: node, assertion: assertion, ttl: config.originTTL)

        case let .receive(node, from, assertion, ttl, viaSync):
            receive(node: node, from: from, assertion: assertion, ttl: ttl, viaSync: viaSync)

        case let .relayFire(node, assertion, ttl):
            // A duplicate from another neighbour may have cancelled it.
            if pendingRelays.remove(key(node, assertion)) != nil {
                broadcast(from: node, assertion: assertion, ttl: ttl)
            }

        case let .syncRound(node):
            for peer in neighbors[node] {
                pull(into: node, from: peer)
            }
            if let interval = config.syncIntervalMs {
                queue.push(.syncRound(node: node), at: now + interval)
            }

        case let .initialSync(node, peer):
            if neighbors[node].contains(peer) {
                pull(into: node, from: peer)
            }

        case let .link(change):
            if change.up {
                neighbors[change.a].insert(change.b)
                neighbors[change.b].insert(change.a)
                if config.syncIntervalMs != nil {
                    let at = now + config.initialSyncDelayMs
                    queue.push(.initialSync(node: change.a, peer: change.b), at: at)
                    queue.push(.initialSync(node: change.b, peer: change.a), at: at)
                }
            } else {
                neighbors[change.a].remove(change.b)
                neighbors[change.b].remove(change.a)
            }
        }
    }

    private func receive(node: Int, from: Int, assertion: Int, ttl: UInt8, viaSync: Bool) {
        // The link went down while the packet was in flight.
        guard neighbors[node].contains(from) else { return }
        let key = key(node, assertion)

        if known[node].contains(assertion) {
            if config.cancelsDuplicateRelays,
               pendingRelays.contains(key),
               firstIngress[key] != from,
               BLEReceivePipeline.shouldCancelScheduledRelayForDuplicate(connectedPeerCount: neighbors[node].count) {
                pendingRelays.remove(key)
            }
            return
        }

        learn(node: node, assertion: assertion, from: from, viaSync: viaSync)
        // Sync responses arrive at TTL 0 and are never re-flooded, unless
        // the proposed change floods them onward as a fresh origin.
        guard !viaSync else {
            if config.reFloodsSyncedAssertions {
                broadcast(from: node, assertion: assertion, ttl: config.originTTL)
            }
            return
        }

        let decision = RelayController.decide(
            ttl: ttl,
            senderIsSelf: false,
            isEncrypted: false,
            isDirectedEncrypted: false,
            isFragment: false,
            isDirectedFragment: false,
            isHandshake: false,
            isAnnounce: false,
            degree: neighbors[node].count,
            highDegreeThreshold: TransportConfig.bleHighDegreeThreshold
        )
        guard decision.shouldRelay else { return }
        pendingRelays.insert(key)
        queue.push(.relayFire(node: node, assertion: assertion, ttl: decision.newTTL), at: now + decision.delayMs)
    }

    private func learn(node: Int, assertion: Int, from: Int, viaSync: Bool) {
        known[node].insert(assertion)
        firstIngress[key(node, assertion)] = from
        coveredPairs += 1
        if outcome.fullCoverageMs == nil, coveredPairs == known.count * spends.count {
            outcome.fullCoverageMs = now
        }

        if outcome.firstDetectionMs == nil, known[node].count >= 2 {
            outcome.firstDetectionMs = now
            outcome.firstDetectionViaSync = viaSync
        }
        for (index, spend) in spends.enumerated()
        where spend.victim == node
            && !informedSpends.contains(index)
            && known[node].contains(where: { $0 != index }) {
            informedSpends.insert(index)
            if viaSync {
                outcome.victimsInformedByFloodAlone = false
            }
        }
        if outcome.victimsInformedMs == nil, informedSpends.count == spends.count {
            outcome.victimsInformedMs = now
        }
    }

    private func broadcast(from node: Int, assertion: Int, ttl: UInt8) {
        for peer in neighbors[node] {
            outcome.deliveries += 1
            guard !dropped() else { continue }
            queue.push(
                .receive(node: peer, from: node, assertion: assertion, ttl: ttl, viaSync: false),
                at: now + latency()
            )
        }
    }

    /// One REQUEST_SYNC exchange: `node` asks `peer` for what it is missing,
    /// and the answer lands after a request and a response hop.
    private func pull(into node: Int, from peer: Int) {
        for assertion in known[peer].subtracting(known[node]) {
            outcome.deliveries += 1
            guard !dropped() else { continue }
            queue.push(
                .receive(node: node, from: peer, assertion: assertion, ttl: 0, viaSync: true),
                at: now + latency() + latency()
            )
        }
    }

    private func key(_ node: Int, _ assertion: Int) -> Int {
        node * max(spends.count, 1) + assertion
    }

    private func latency() -> Int {
        Int.random(in: config.linkLatencyMs, using: &rng)
    }

    private func dropped() -> Bool {
        config.lossRate > 0 && Double.random(in: 0..<1, using: &rng) < config.lossRate
    }
}

// MARK: - Tests

@Suite("Offline payment fork detection (research sketch)")
struct OfflinePaymentForkDetectionTests {
    private static let maxLatencyMs = ForkSim.Config().linkLatencyMs.upperBound
    /// `RelayController` relays sparse chains (degree <= 2) within 10...40 ms.
    private static let maxSparseRelayJitterMs = 40
    private static let syncIntervalMs = Int(TransportConfig.syncMessageIntervalSeconds * 1_000)

    /// Victims seven hops apart on a chain: TTL 7 just reaches, so each
    /// victim hears the other's assertion by flood alone, within one latency
    /// per hop plus one relay jitter per intermediate node.
    @Test
    func forkWithinFloodRangeIsSeenByBothVictimsFromTheFloodAlone() throws {
        var config = ForkSim.Config()
        config.syncIntervalMs = nil
        let outcome = ForkSim(
            config: config,
            topology: .line(8),
            spends: [.init(victim: 0), .init(victim: 7)],
            seed: 1
        ).run()

        let informed = try #require(outcome.victimsInformedMs)
        #expect(informed <= 7 * Self.maxLatencyMs + 6 * Self.maxSparseRelayJitterMs)
    }

    /// Victims 15 hops apart: each flood stops after 7 hops, so the two
    /// never overlap and no node can see the fork without sync. Sync then
    /// carries it about one hop per round, because nothing learned through
    /// sync is re-flooded.
    @Test
    func forkBeyondFloodRangeIsOnlyCaughtByGossipSync() throws {
        let spends: [ForkSim.Spend] = [.init(victim: 0), .init(victim: 15)]

        var floodOnly = ForkSim.Config()
        floodOnly.syncIntervalMs = nil
        let unsynced = ForkSim(config: floodOnly, topology: .line(16), spends: spends, seed: 2).run()
        #expect(unsynced.firstDetectionMs == nil)

        let synced = ForkSim(topology: .line(16), spends: spends, seed: 2).run()
        let informed = try #require(synced.victimsInformedMs)
        let floodBound = 7 * Self.maxLatencyMs + 6 * Self.maxSparseRelayJitterMs
        // 7 hops by flood, then 8 by sync at worst one interval plus a
        // request and a response each.
        #expect(informed > floodBound)
        #expect(informed <= floodBound + 8 * (Self.syncIntervalMs + 2 * Self.maxLatencyMs))
    }

    /// The same 15-hop chain with the proposed change: one sync exchange at
    /// the point where the two floods stopped, then a fresh TTL-7 flood,
    /// covers what took eight sync rounds without it.
    @Test
    func syncReFloodCarriesAForkBeyondFloodRangeAfterOneSyncExchange() throws {
        var config = ForkSim.Config()
        config.reFloodsSyncedAssertions = true
        let outcome = ForkSim(
            config: config,
            topology: .line(16),
            spends: [.init(victim: 0), .init(victim: 15)],
            seed: 2
        ).run()

        let informed = try #require(outcome.victimsInformedMs)
        let floodBound = 7 * Self.maxLatencyMs + 6 * Self.maxSparseRelayJitterMs
        // Flood to the middle, one sync exchange, re-flood to the far end.
        // The re-flooding node sends immediately, so 7 hops carry only 6
        // relay jitters, the same as an origin flood.
        #expect(informed <= floodBound + Self.syncIntervalMs + 2 * Self.maxLatencyMs + floodBound)
    }

    /// The partition attack: two crowds with no link between them. Nobody
    /// can see the fork until someone bridges them; after that, the initial
    /// sync crosses the bridge and sync carries it on hop by hop.
    @Test
    func partitionedVictimsCannotSeeTheForkUntilTheMeshesAreBridged() throws {
        var rng = ForkSimRNG(seed: 3)
        let first = ForkSimTopology.crowd(count: 30, sideMeters: 100, rangeMeters: 30, maxDegree: 8, rng: &rng)
        let second = ForkSimTopology.crowd(count: 30, sideMeters: 100, rangeMeters: 30, maxDegree: 8, rng: &rng)
        let topology = ForkSimTopology.disjoint(first, second)
        let victimA = 0
        let victimB = 30 + 29
        let bridgeA = 29
        let bridgeB = 30
        let bridgeAtMs = 10 * 60 * 1_000

        let outcome = ForkSim(
            topology: topology,
            spends: [.init(victim: victimA), .init(victim: victimB)],
            linkChanges: [.init(a: bridgeA, b: bridgeB, atMs: bridgeAtMs)],
            seed: 3
        ).run()

        let detected = try #require(outcome.firstDetectionMs)
        let informed = try #require(outcome.victimsInformedMs)
        #expect(detected >= bridgeAtMs)

        let hopsA = try #require(first.hops(from: bridgeA)[victimA])
        let hopsB = try #require(second.hops(from: bridgeB - 30)[victimB - 30])
        let perHop = Self.syncIntervalMs + 2 * Self.maxLatencyMs
        let crossing = ForkSim.Config().initialSyncDelayMs + 2 * Self.maxLatencyMs
        #expect(informed <= bridgeAtMs + crossing + max(hopsA, hopsB) * perHop)
    }

    /// Prints the distribution of "time until every victim knows" across
    /// randomized crowds. Run it and read the table in the test log; the only
    /// assertion is that sync eventually catches every fork in a connected
    /// mesh, even with packet loss.
    @Test
    func reportDetectionLatency() {
        struct Scenario {
            let name: String
            let phones: Int
            let sideMeters: Double
            let lossRate: Double
            var cancelsDuplicateRelays = true
            let forks: Int
            let trials: Int
        }
        let scenarios = [
            Scenario(name: "40 phones, 120 m square", phones: 40, sideMeters: 120, lossRate: 0, forks: 2, trials: 100),
            Scenario(name: "40 phones, 120 m, 10% loss", phones: 40, sideMeters: 120, lossRate: 0.1, forks: 2, trials: 100),
            Scenario(name: "150 phones, 250 m square", phones: 150, sideMeters: 250, lossRate: 0, forks: 2, trials: 100),
            Scenario(name: "150 phones, 250 m, 10% loss", phones: 150, sideMeters: 250, lossRate: 0.1, forks: 2, trials: 100),
            Scenario(name: "150 phones, 250 m, 3-way fork", phones: 150, sideMeters: 250, lossRate: 0.1, forks: 3, trials: 100),
            Scenario(name: "40 phones, 120 m, no relay cancellation", phones: 40, sideMeters: 120, lossRate: 0, cancelsDuplicateRelays: false, forks: 2, trials: 100),
            Scenario(name: "150 phones, 250 m, no relay cancellation", phones: 150, sideMeters: 250, lossRate: 0, cancelsDuplicateRelays: false, forks: 2, trials: 100),
        ]

        var lines = [
            "",
            "| scenario | victim hops (mean) | p50 | p90 | p99 | max | seen by flood alone |",
            "| --- | --- | --- | --- | --- | --- | --- |",
        ]
        for scenario in scenarios {
            var informed: [Int] = []
            var floodOnly = 0
            var totalHops = 0
            var undetected = 0
            for trial in 0..<scenario.trials {
                let seed = UInt64(trial + 1) &* 0x1000_0001 &+ UInt64(scenario.phones)
                var rng = ForkSimRNG(seed: seed)
                let topology = ForkSimTopology.crowd(
                    count: scenario.phones,
                    sideMeters: scenario.sideMeters,
                    rangeMeters: 30,
                    maxDegree: 8,
                    rng: &rng
                )
                let victims = Array((0..<scenario.phones).shuffled(using: &rng).prefix(scenario.forks))
                totalHops += topology.hops(from: victims[0])[victims[1]] ?? 0

                var config = ForkSim.Config()
                config.lossRate = scenario.lossRate
                config.cancelsDuplicateRelays = scenario.cancelsDuplicateRelays
                let outcome = ForkSim(
                    config: config,
                    topology: topology,
                    spends: victims.map { ForkSim.Spend(victim: $0) },
                    seed: seed
                ).run()

                guard let time = outcome.victimsInformedMs else {
                    undetected += 1
                    continue
                }
                informed.append(time)
                if outcome.victimsInformedByFloodAlone {
                    floodOnly += 1
                }
            }
            #expect(undetected == 0, "\(scenario.name): \(undetected) forks never reached every victim")

            let sorted = informed.sorted()
            lines.append(
                "| \(scenario.name) | "
                    + String(format: "%.1f", Double(totalHops) / Double(scenario.trials)) + " | "
                    + [0.5, 0.9, 0.99].map { Self.seconds(Self.percentile(sorted, $0)) }.joined(separator: " | ")
                    + " | \(Self.seconds(sorted.last ?? 0)) | \(floodOnly * 100 / scenario.trials)% |"
            )
        }
        print(lines.joined(separator: "\n"))
    }

    /// Production sync against re-flooding synced assertions, on identical
    /// crowds, victims, and seeds per trial. Cost runs every trial until
    /// every phone holds both assertions, so a faster variant doesn't look
    /// cheaper just by stopping sooner. Prints a table; asserts only that
    /// every fork reaches every victim and every phone.
    @Test
    func reportSyncReFloodComparison() {
        struct Environment {
            let name: String
            let phones: Int
            let sideMeters: Double
            let lossRate: Double
            var partitioned = false
            let trials: Int
        }
        struct Variant {
            let name: String
            let cancelsDuplicateRelays: Bool
            let reFloodsSyncedAssertions: Bool
        }
        let environments = [
            Environment(name: "40 phones, 120 m", phones: 40, sideMeters: 120, lossRate: 0, trials: 100),
            Environment(name: "150 phones, 250 m", phones: 150, sideMeters: 250, lossRate: 0, trials: 100),
            Environment(name: "150 phones, 250 m, 10% loss", phones: 150, sideMeters: 250, lossRate: 0.1, trials: 100),
            Environment(name: "2 × 40 phones, bridged at 10 min", phones: 40, sideMeters: 120, lossRate: 0, partitioned: true, trials: 50),
        ]
        let variants = [
            Variant(name: "production", cancelsDuplicateRelays: true, reFloodsSyncedAssertions: false),
            Variant(name: "re-flood synced", cancelsDuplicateRelays: true, reFloodsSyncedAssertions: true),
            Variant(name: "re-flood + no cancellation", cancelsDuplicateRelays: false, reFloodsSyncedAssertions: true),
        ]
        let bridgeAtMs = 10 * 60 * 1_000

        var lines = [
            "",
            "Times for the bridged scenario are measured from the moment of bridging.",
            "| environment | variant | p50 | p90 | p99 | all phones know (p90) | radio sends per phone |",
            "| --- | --- | --- | --- | --- | --- | --- |",
        ]
        for environment in environments {
            let phonesInMesh = environment.partitioned ? 2 * environment.phones : environment.phones
            for variant in variants {
                var informed: [Int] = []
                var coverage: [Int] = []
                var sends = 0
                var unfinished = 0
                for trial in 0..<environment.trials {
                    // Depends only on the environment and trial, so every
                    // variant sees the same crowds, victims, and bridge.
                    let seed = UInt64(trial + 1) &* 0x2000_0003
                        &+ UInt64(environment.phones)
                        &+ UInt64(environment.lossRate * 100)
                        &+ (environment.partitioned ? 7 : 0)
                    var rng = ForkSimRNG(seed: seed)
                    let topology: ForkSimTopology
                    let spends: [ForkSim.Spend]
                    var links: [ForkSim.LinkChange] = []
                    var startMs = 0
                    if environment.partitioned {
                        let first = ForkSimTopology.crowd(count: environment.phones, sideMeters: environment.sideMeters, rangeMeters: 30, maxDegree: 8, rng: &rng)
                        let second = ForkSimTopology.crowd(count: environment.phones, sideMeters: environment.sideMeters, rangeMeters: 30, maxDegree: 8, rng: &rng)
                        topology = .disjoint(first, second)
                        let n = environment.phones
                        spends = [
                            .init(victim: Int.random(in: 0..<n, using: &rng)),
                            .init(victim: n + Int.random(in: 0..<n, using: &rng)),
                        ]
                        links = [.init(
                            a: Int.random(in: 0..<n, using: &rng),
                            b: n + Int.random(in: 0..<n, using: &rng),
                            atMs: bridgeAtMs
                        )]
                        startMs = bridgeAtMs
                    } else {
                        topology = ForkSimTopology.crowd(count: environment.phones, sideMeters: environment.sideMeters, rangeMeters: 30, maxDegree: 8, rng: &rng)
                        spends = (0..<environment.phones).shuffled(using: &rng).prefix(2).map { ForkSim.Spend(victim: $0) }
                    }

                    var config = ForkSim.Config()
                    config.lossRate = environment.lossRate
                    config.cancelsDuplicateRelays = variant.cancelsDuplicateRelays
                    config.reFloodsSyncedAssertions = variant.reFloodsSyncedAssertions
                    config.runsToFullCoverage = true
                    let outcome = ForkSim(config: config, topology: topology, spends: spends, linkChanges: links, seed: seed).run()

                    guard let time = outcome.victimsInformedMs, let covered = outcome.fullCoverageMs else {
                        unfinished += 1
                        continue
                    }
                    informed.append(time - startMs)
                    coverage.append(covered - startMs)
                    sends += outcome.deliveries
                }
                #expect(unfinished == 0, "\(environment.name), \(variant.name): \(unfinished) trials never reached every phone")

                let sorted = informed.sorted()
                let perPhone = Double(sends) / Double(max(informed.count, 1) * phonesInMesh)
                lines.append(
                    "| \(environment.name) | \(variant.name) | "
                        + [0.5, 0.9, 0.99].map { Self.seconds(Self.percentile(sorted, $0)) }.joined(separator: " | ")
                        + " | \(Self.seconds(Self.percentile(coverage.sorted(), 0.9))) | "
                        + String(format: "%.1f", perPhone) + " |"
                )
            }
        }
        print(lines.joined(separator: "\n"))
    }

    private static func percentile(_ sorted: [Int], _ fraction: Double) -> Int {
        guard !sorted.isEmpty else { return 0 }
        let index = Int((Double(sorted.count - 1) * fraction).rounded())
        return sorted[min(sorted.count - 1, index)]
    }

    private static func seconds(_ milliseconds: Int) -> String {
        String(format: "%.1f s", Double(milliseconds) / 1_000)
    }
}
