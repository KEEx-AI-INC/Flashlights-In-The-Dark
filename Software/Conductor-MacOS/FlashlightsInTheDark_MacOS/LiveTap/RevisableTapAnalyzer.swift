import Foundation

/// Bounded, pure interpretation of already-registered physical key events.
/// There is deliberately no renderer, source-time history, timer, or command API.
/// Ranking is a continuity heuristic, NOT a posterior probability or proof of beat count.
struct RevisableTapAnalyzer {
    static let maximumRows = 64
    static let maximumHypotheses = 24
    static let maximumBeatSpan = 64
    static let endpointAllowance = 0.020
    static let maximumEventAge = 0.250

    enum AnchorKind: String { case opening, operatorAnchor }
    enum ScoreStatus: String {
        case noAnchor = "NO REFERENCE"
        case openingAnchored = "OPENING REFERENCE • ESTIMATED"
        case operatorAnchored = "OPERATOR ANCHORED"
        case unverified = "SCORE UNVERIFIED • RANKED ESTIMATES"
    }
    enum Disposition: String {
        case anchor = "REAL ANCHOR"
        case associated = "ESTIMATED BEAT"
        case extra = "POSSIBLE EXTRA TAP"
        case unresolved = "UNRESOLVED TAP"
        case reentry = "PROVISIONAL REENTRY"
        case afterScore = "AFTER SCORE BOUNDARY"
    }
    enum Confidence: String { case asserted, modelSupported, provisional, unresolved }
    struct Row {
        let id: Int
        let timestamp: Double
        /// Prediction captured once, before interpreting this event; never revised.
        let originalPrediction: Double?
        var selectedQuarter: Double?
        var candidateQuarters: [Double]
        var candidateDispositions: [Disposition]
        var disposition: Disposition
        var confidence: Confidence
        var revision: Int
        var provenance: String
    }
    struct HypothesisSummary {
        let rank: Int
        let quarter: Double
        let lastEventID: Int
        let lastTimestamp: Double
        let tempoOffset: Double
        let rankingCost: Double
        let recentBeatSpans: [Int]
    }
    struct TempoProposal {
        let endingEventID: Int
        let endingTimestamp: Double
        let quarterInterval: Double
        let offset: Double
        let coherent: Bool
        let supportingIntervals: Int
        let provenance: String
    }
    struct ObservedAverage {
        let firstEventID: Int
        let lastEventID: Int
        let firstTimestamp: Double
        let lastTimestamp: Double
        let firstQuarter: Double
        let lastQuarter: Double
        let requestedStartQuarter: Double
        let coveredMeasures: Double
        let quarterInterval: Double
        let offset: Double
        let provenance: String
    }
    struct Snapshot {
        var rows: [Row] = []
        var hypotheses: [HypothesisSummary] = []
        var scoreStatus: ScoreStatus = .noAnchor
        var uncertaintyReason = ""
        var tempoProposal: TempoProposal?
        var fourMeasureAverage: ObservedAverage?
        var revisionCount = 0
        var analysisSequence = 0
        var beamWasPruned = false
        var rejectedInputs = 0
        var totalRecorded = 0
        /// Candidates are never advertised as exhaustive after bounded search/pruning.
        var candidateSetIsExhaustive = true
    }
    private struct Assignment {
        let id: Int
        let time: Double
        let quarter: Int?
        let span: Int?
        let disposition: Disposition
        let segment: Int
    }
    private struct Path {
        var quarter: Int
        var time: Double
        var eventID: Int
        var feasible: ClosedRange<Double>
        var offset: Double
        var cost: Double
        var segment: Int
        var assignments: [Assignment]
    }
    let grid: MeasureGrid
    private(set) var snapshot = Snapshot()
    private var paths: [Path] = []
    private var anchorKind: AnchorKind = .opening
    private var absoluteAmbiguity = false
    private var lastID: Int?
    private var lastTimestamp: Double?

    init(grid: MeasureGrid) { self.grid = grid }
    mutating func reset() { self = RevisableTapAnalyzer(grid: grid) }

    /// Only the true opening or an explicit operator assertion establishes an origin.
    /// The supplied timestamp is the physical event, never the native restart deadline.
    @discardableResult mutating func begin(id: Int, timestamp: Double, quarter: Double = -28,
                                          seedOffset: Double = 0, anchor: AnchorKind = .opening) -> Bool {
        guard id > 0, timestamp.isFinite, timestamp >= 0, quarter.isFinite,
              quarter.rounded() == quarter, seedOffset.isFinite, (-30...10).contains(seedOffset),
              (anchor == .opening && quarter == -28) ||
              (anchor == .operatorAnchor && grid.bars.contains(where: { $0.start == quarter })) else { return false }
        reset(); anchorKind = anchor
        let a = Assignment(id: id, time: timestamp, quarter: Int(quarter), span: nil,
                           disposition: .anchor, segment: 0)
        paths = [Path(quarter: Int(quarter), time: timestamp, eventID: id,
                      feasible: (timestamp - Self.endpointAllowance)...(timestamp + Self.endpointAllowance),
                      offset: seedOffset, cost: 0, segment: 0, assignments: [a])]
        lastID = id; lastTimestamp = timestamp
        snapshot.rows = [Row(id: id, timestamp: timestamp, originalPrediction: nil,
                             selectedQuarter: quarter, candidateQuarters: [quarter], candidateDispositions: [.anchor], disposition: .anchor,
                             confidence: .asserted, revision: 0,
                             provenance: anchor == .opening ? "Actual first Space asserts opening q−28; tempo seed is not an observation."
                             : "Explicit operator measure assertion at actual Space time; native restart time is separate.")]
        snapshot.totalRecorded = 1; snapshot.analysisSequence = 1
        refresh()
        return true
    }

    /// Call after immediate input feedback. `now` is the validated receipt time, not a
    /// queued worker's later execution time. Stale, duplicate and nonmonotonic inputs
    /// cannot change the hypothesis/history. IDs and timestamps are monotonic per epoch.
    @discardableResult mutating func record(id: Int, timestamp: Double, now: Double) -> Bool {
        guard let priorID = lastID, let priorTime = lastTimestamp, !paths.isEmpty,
              id > priorID, timestamp.isFinite, now.isFinite, timestamp > priorTime,
              now >= timestamp, now - timestamp <= Self.maximumEventAge else {
            snapshot.rejectedInputs += 1; return false
        }
        let originalPrediction = prediction(at: timestamp)
        snapshot.rows.append(Row(id: id, timestamp: timestamp, originalPrediction: originalPrediction,
                                 selectedQuarter: nil, candidateQuarters: [], candidateDispositions: [], disposition: .unresolved,
                                 confidence: .unresolved, revision: 0, provenance: "Awaiting current evidence."))
        if snapshot.rows.count > Self.maximumRows { snapshot.rows.removeFirst() }
        lastID = id; lastTimestamp = timestamp
        snapshot.totalRecorded += 1; snapshot.analysisSequence += 1
        let firstKeptID = snapshot.rows[0].id
        var candidates: [Path] = []
        candidates.reserveCapacity(Self.maximumHypotheses * (Self.maximumBeatSpan + 1))
        var feasibleCurrentQuarters = Set<Int>()
        var exceededSearch = false
        for prior in paths {
            if prior.quarter >= 535 {
                var terminal = prior
                terminal.assignments.append(.init(id: id, time: timestamp, quarter: nil, span: nil,
                                                  disposition: .afterScore, segment: prior.segment))
                candidates.append(terminal)
                continue
            }
            let remaining = min(Self.maximumBeatSpan, 535 - prior.quarter)
            var branches = 0
            var smallestTempoChange = Double.infinity
            if remaining > 0 {
                for span in 1...remaining {
                    let q = prior.quarter + span
                    guard let window = Self.admit(from: prior.quarter, to: q, time: timestamp,
                                                  prior: prior.feasible) else { continue }
                    let fitted = Self.fitOffset(from: prior.quarter, to: q, elapsed: timestamp - prior.time)
                    let tempoChange = abs(fitted - prior.offset)
                    smallestTempoChange = min(smallestTempoChange, tempoChange)
                    let change = tempoChange / 12
                    // A decaying continuity prior allows fresh evidence to revise a
                    // previous estimate. A cheap skipped-beat prior is not beat proof.
                    let score = 0.88 * prior.cost + change + 0.08 * Double(span - 1)
                    var next = prior
                    next.quarter = q; next.time = timestamp; next.eventID = id
                    next.feasible = window; next.offset = fitted; next.cost = score
                    next.assignments.append(.init(id: id, time: timestamp, quarter: q, span: span,
                                                  disposition: .associated, segment: prior.segment))
                    candidates.append(next); branches += 1; feasibleCurrentQuarters.insert(q)
                }
            }
            // A large, apparently valid change can instead be an accidental
            // extra press. Keep one penalized rival so later real events can revise
            // the event's role, rather than making an early beat label irrevocable.
            // This is an explicit heuristic alternative, not an expanded BPM range.
            let priorSamples = realSamples(prior)
            var hasEstablishedCadence = priorSamples.count >= 3 && prior.assignments.last?.id == prior.eventID
            if hasEstablishedCadence {
                let a = priorSamples[priorSamples.count - 3], b = priorSamples[priorSamples.count - 2]
                let precedingOffset = Self.fitOffset(from: a.quarter!, to: b.quarter!, elapsed: b.time - a.time)
                hasEstablishedCadence = abs(precedingOffset - prior.offset) <= 8
            }
            if branches > 0 && smallestTempoChange >= 12 && hasEstablishedCadence &&
                prior.cost <= (paths.first?.cost ?? prior.cost) + 1 {
                var skipped = prior
                skipped.cost = prior.cost * 0.88 + 4.5
                skipped.assignments.append(.init(id: id, time: timestamp, quarter: nil, span: nil,
                                                 disposition: .extra, segment: prior.segment))
                candidates.append(skipped)
                markUnverified("Large tempo change versus extra press is unresolved. Later taps may revise the selected event role without establishing absolute score truth.")
            }
            let beyondBound = prior.quarter + Self.maximumBeatSpan + 1 <= 535 &&
                timestamp - prior.time >= Self.duration(from: prior.quarter,
                    to: prior.quarter + Self.maximumBeatSpan + 1, offset: 10) - 2 * Self.endpointAllowance
            if beyondBound { exceededSearch = true }
            if branches == 0 {
                var next = prior
                let minimum = Self.duration(from: prior.quarter, to: prior.quarter + 1, offset: 10)
                if beyondBound {
                    // A long gap is allowed to resume useful local analysis, but its
                    // absolute label is only a bounded search seed, never a new anchor.
                    let projected = Self.advance(from: Double(prior.quarter), seconds: timestamp - prior.time,
                                                 offset: prior.offset)
                    // Clamp in Double before conversion, including overflow to infinity.
                    let bounded = min(534.0, max(Double(prior.quarter + 1), projected))
                    let guess = Int(bounded.rounded())
                    next.quarter = guess; next.time = timestamp; next.eventID = id
                    next.feasible = (timestamp - Self.endpointAllowance)...(timestamp + Self.endpointAllowance)
                    next.cost = prior.cost * 0.88 + 6; next.segment += 1
                    next.assignments.append(.init(id: id, time: timestamp, quarter: guess, span: nil,
                                                  disposition: .reentry, segment: next.segment))
                    feasibleCurrentQuarters.insert(guess)
                } else {
                    let disposition: Disposition = timestamp - prior.time < minimum - 2 * Self.endpointAllowance
                        ? .extra : .unresolved
                    next.cost = prior.cost * 0.88 + (disposition == .extra ? 1.5 : 5)
                    next.assignments.append(.init(id: id, time: timestamp, quarter: nil, span: nil,
                                                  disposition: disposition, segment: prior.segment))
                }
                candidates.append(next)
            }
        }
        if feasibleCurrentQuarters.count > 1 {
            markUnverified("Multiple permitted beat spans fit real input. Later regular cadence can rank them but cannot prove a whole-beat offset.")
        }
        if exceededSearch {
            snapshot.beamWasPruned = true; snapshot.candidateSetIsExhaustive = false
            markUnverified("Gap exceeds bounded beat-span search. Reentry labels are provisional; explicit measure anchor is needed for known score position.")
        }
        candidates.sort(by: Self.pathPrecedes)
        // Bound stale low-ranking event-role alternatives as well as beam width.
        // The removal is disclosed and cannot restore absolute certainty.
        let rankedCandidates = candidates.filter { $0.cost <= (candidates.first?.cost ?? 0) + 6 }
        // Preserve distinct current score offsets before adding a second history for
        // the same endpoint. The entire beam, including old assignments, is bounded.
        var kept: [Path] = [], seen = Set<String>()
        for candidate in rankedCandidates {
            let key = "\(candidate.quarter):\(candidate.eventID):\(candidate.segment)"
            if seen.insert(key).inserted, kept.count < Self.maximumHypotheses { kept.append(candidate) }
        }
        if kept.count < Self.maximumHypotheses {
            var signatures = Set(kept.map(Self.signature))
            for candidate in rankedCandidates where kept.count < Self.maximumHypotheses {
                if signatures.insert(Self.signature(candidate)).inserted { kept.append(candidate) }
            }
        }
        if candidates.count > kept.count {
            snapshot.beamWasPruned = true; snapshot.candidateSetIsExhaustive = false
            // Deduplication too must never manufacture a newly verified score origin.
            markUnverified("Alternative histories were bounded or merged. Selected labels remain estimates, not proof of absolute score position.")
        }
        paths = kept.sorted(by: Self.pathPrecedes).map { path in
            var p = path; p.assignments.removeAll { $0.id < firstKeptID }; return p
        }
        if let current = paths.first?.assignments.last, current.disposition == .unresolved {
            markUnverified("Input cannot currently be assigned within the permitted tempo envelope. The physical event remains visible.")
        }
        refresh()
        return true
    }

    func prediction(at timestamp: Double) -> Double? {
        guard timestamp.isFinite, let path = paths.first, timestamp >= path.time else { return nil }
        return min(535, Self.advance(from: Double(path.quarter), seconds: timestamp - path.time, offset: path.offset))
    }
    private mutating func markUnverified(_ reason: String) {
        absoluteAmbiguity = true
        if snapshot.uncertaintyReason.isEmpty { snapshot.uncertaintyReason = reason }
    }
    private static func pathPrecedes(_ a: Path, _ b: Path) -> Bool {
        if abs(a.cost - b.cost) > 1e-12 { return a.cost < b.cost }
        if a.quarter != b.quarter { return a.quarter < b.quarter }
        return a.eventID > b.eventID
    }
    private static func signature(_ p: Path) -> String {
        "\(p.quarter):\(p.eventID):" + p.assignments.suffix(6).map { "\($0.id)=\($0.quarter ?? -999)" }.joined(separator: ",")
    }
    private mutating func refresh() {
        guard let best = paths.first else { return }
        snapshot.scoreStatus = absoluteAmbiguity ? .unverified :
            (anchorKind == .operatorAnchor ? .operatorAnchored : .openingAnchored)
        let chosen = Dictionary(uniqueKeysWithValues: best.assignments.map { ($0.id, $0) })
        var alternatives: [Int: Set<Int>] = [:]
        var roles: [Int: Set<String>] = [:]
        for path in paths { for a in path.assignments {
            if let q = a.quarter { alternatives[a.id, default: []].insert(q) }
            roles[a.id, default: []].insert(a.disposition.rawValue)
        }}
        for index in snapshot.rows.indices {
            let row = snapshot.rows[index]
            guard let assignment = chosen[row.id] else { continue }
            let q = assignment.quarter.map(Double.init)
            let candidates = (alternatives[row.id] ?? []).sorted().map(Double.init)
            let wasInterpreted = !row.provenance.hasPrefix("Awaiting")
            let changed = row.selectedQuarter != q || row.disposition != assignment.disposition
            snapshot.rows[index].selectedQuarter = q
            snapshot.rows[index].candidateQuarters = candidates
            snapshot.rows[index].candidateDispositions = (roles[row.id] ?? []).sorted().compactMap(Disposition.init(rawValue:))
            snapshot.rows[index].disposition = assignment.disposition
            if assignment.disposition == .anchor { continue }
            snapshot.rows[index].confidence = q == nil ? .unresolved :
                (absoluteAmbiguity ? .provisional : .modelSupported)
            if changed && wasInterpreted {
                snapshot.rows[index].revision += 1; snapshot.revisionCount += 1
            }
            let revision = snapshot.rows[index].revision
            switch assignment.disposition {
            case .associated:
                snapshot.rows[index].provenance = "Estimated \(assignment.span ?? 0)-quarter span between actual events; \(candidates.count) retained label(s)."
                    + (revision > 0 ? " Revised \(revision) time(s) using later real taps; past audio is unchanged." : " Continuity ranking is not proof.")
            case .extra:
                snapshot.rows[index].provenance = "Possible extra press under the selected history. Physical timestamp retained; a competing admitted beat role may remain."
            case .unresolved:
                snapshot.rows[index].provenance = "No currently admitted beat span. Physical timestamp retained; no invented beat observation."
            case .reentry:
                snapshot.rows[index].provenance = "Long-gap prediction seeds a new local segment. No interval or four-measure average crosses this gap."
            case .afterScore:
                snapshot.rows[index].provenance = "Physical event retained after estimated q535; no fabricated score endpoint or tempo interval."
            case .anchor: break
            }
        }
        snapshot.hypotheses = paths.enumerated().map { i, p in
            HypothesisSummary(rank: i + 1, quarter: Double(p.quarter), lastEventID: p.eventID,
                              lastTimestamp: p.time, tempoOffset: p.offset, rankingCost: p.cost,
                              recentBeatSpans: p.assignments.suffix(4).compactMap(\.span))
        }
        snapshot.tempoProposal = makeProposal(best)
        snapshot.fourMeasureAverage = makeAverage(best)
    }
    private func realSamples(_ path: Path) -> [Assignment] {
        path.assignments.filter { $0.quarter != nil && $0.segment == path.segment }
    }
    private func makeProposal(_ path: Path) -> TempoProposal? {
        let samples = realSamples(path)
        guard samples.count >= 2, let last = samples.last, last.id == lastID,
              last.disposition == .associated, let endQ = last.quarter else { return nil }
        // Two actual spans damp alternating timestamp jitter without smoothing over
        // a detected extreme tempo change. The current span is the fast proposal.
        let previous = samples[samples.count - 2]
        guard let startQ = previous.quarter, endQ > startQ else { return nil }
        let interval = (last.time - previous.time) / Double(endQ - startQ)
        let recent = Array(samples.suffix(3))
        var coherent = recent.count == 3
        if coherent {
            let a = recent[0], b = recent[1]
            let previousOffset = Self.fitOffset(from: a.quarter!, to: b.quarter!, elapsed: b.time - a.time)
            coherent = abs(previousOffset - path.offset) <= 8
        }
        // Only advertise cross-hypothesis coherence when every retained endpoint
        // agrees on the current span and local tempo; absolute labels can differ.
        for other in paths {
            guard let latest = other.assignments.last, latest.id == last.id,
                  latest.disposition == .associated, latest.span == last.span,
                  abs(other.offset - path.offset) <= 8 else { coherent = false; break }
        }
        return .init(endingEventID: last.id, endingTimestamp: last.time,
                     quarterInterval: interval, offset: path.offset, coherent: coherent,
                     supportingIntervals: min(2, samples.count - 1),
                     provenance: coherent ? "Coherent relative cadence from actual endpoint intervals; absolute score may remain unverified."
                     : "Provisional latest actual span; not a verified tempo or score command.")
    }
    private func makeAverage(_ path: Path) -> ObservedAverage? {
        let samples = realSamples(path)
        guard let last = samples.last, let end = last.quarter else { return nil }
        let cutoff = grid.fourMeasureStart(endingAt: Double(end))
        // Choose the first ACTUAL endpoint inside the exact meter-derived window.
        // Never interpolate a timestamp at the moving boundary. Coverage is explicit.
        guard let first = samples.first(where: { Double($0.quarter!) >= cutoff }),
              let start = first.quarter, end > start, last.time > first.time else { return nil }
        return .init(firstEventID: first.id, lastEventID: last.id,
                     firstTimestamp: first.time, lastTimestamp: last.time,
                     firstQuarter: Double(start), lastQuarter: Double(end), requestedStartQuarter: cutoff,
                     coveredMeasures: grid.coordinate(Double(end)) - grid.coordinate(Double(start)),
                     quarterInterval: (last.time - first.time) / Double(end - start),
                     offset: Self.fitOffset(from: start, to: end, elapsed: last.time - first.time),
                     provenance: "Real observed endpoints within the last four actual score measures; partial coverage is reported, never synthesized.")
    }
    private static func duration(from a: Int, to b: Int, offset: Double) -> Double {
        let early = max(0, min(b, 116) - min(a, 116))
        let late = max(0, b - max(a, 116))
        return Double(early) * 60 / (102 + offset) + Double(late) * 60 / (72 + offset)
    }
    private static func admit(from a: Int, to b: Int, time: Double,
                              prior: ClosedRange<Double>) -> ClosedRange<Double>? {
        let lower = max(prior.lowerBound + duration(from: a, to: b, offset: 10), time - endpointAllowance)
        let upper = min(prior.upperBound + duration(from: a, to: b, offset: -30), time + endpointAllowance)
        guard lower <= upper + 1e-9 else { return nil }
        return lower...max(lower, upper)
    }
    private static func fitOffset(from a: Int, to b: Int, elapsed: Double) -> Double {
        var lower = -30.0, upper = 10.0
        for _ in 0..<32 {
            let middle = (lower + upper) / 2
            if duration(from: a, to: b, offset: middle) > elapsed { lower = middle } else { upper = middle }
        }
        return (lower + upper) / 2
    }
    private static func advance(from q: Double, seconds: Double, offset: Double) -> Double {
        if q < 116 {
            let before = (116 - q) * 60 / (102 + offset)
            if seconds <= before { return q + seconds * (102 + offset) / 60 }
            return 116 + (seconds - before) * (72 + offset) / 60
        }
        return q + seconds * (72 + offset) / 60
    }
}
