import CoreML
import FluidAudio
import Foundation

enum SpeakerSplit {
    struct Turn: Equatable, Sendable {
        var speaker: String
        var start: Double
        var end: Double
    }

    private static let pairLock = NSLock()
    private static var pairSnapshot: [(String, String, Float)] = []

    static func latestVoicePairs() -> [(String, String, Float)] {
        pairLock.lock()
        defer { pairLock.unlock() }
        return pairSnapshot
    }

    static func prepareModels() async {
        _ = try? await DiarizerModels.downloadIfNeeded(configuration: modelConfiguration())
    }

    static func separate(url: URL, feed: InspectFeed? = nil) async throws -> [Turn] {
        feed?.set(L10n.t("inspect.model"))
        try await feed?.checkpoint()
        let models = try await DiarizerModels.downloadIfNeeded(configuration: modelConfiguration())
        return try await Task.detached(priority: .userInitiated) {
            try await feed?.checkpoint()
            feed?.set(L10n.t("inspect.samples"))
            let samples = try AudioConverter().resampleAudioFile(url)
            let seconds = Double(samples.count) / 16_000
            feed?.set(L10n.t("inspect.cluster"))
            var best: [Turn] = []
            var bestSpoken = 0.0
            if let whole = try? await offline(url: url, threshold: 0.6) {
                let spoken = spokenDuration(whole)
                if spoken > bestSpoken {
                    best = whole
                    bestSpoken = spoken
                }
            }
            if !covers(spoken: bestSpoken, seconds: seconds) {
                feed?.set(L10n.t("inspect.backup"))
                if let streamed = try? await online(url: url) {
                    let spoken = spokenDuration(streamed)
                    if spoken > bestSpoken {
                        best = streamed
                        bestSpoken = spoken
                    }
                }
            }
            if covers(spoken: bestSpoken, seconds: seconds), !best.isEmpty {
                return await remember(best, samples: samples, models: models, feed: feed, seconds: seconds)
            }
            let islands = (try? await windowed(samples: samples, models: models, feed: feed)) ?? []
            let islandSpoken = spokenDuration(islands)
            if islandSpoken > bestSpoken * 1.15, !islands.isEmpty {
                print(String(format: "[Mimika] window fallback, spoken %.1fs of %.1fs", islandSpoken, seconds))
                return islands
            }
            if !best.isEmpty {
                return await remember(best, samples: samples, models: models, feed: feed, seconds: seconds)
            }
            print(String(format: "[Mimika] window fallback, spoken %.1fs of %.1fs", islandSpoken, seconds))
            return islands
        }.value
    }

    static func turns(from url: URL) async throws -> [Turn] {
        try await separate(url: url)
    }

    /// Nudges the last analysis toward the number the person chose.
    /// 1...4 is exact. 5 means five or more. Stops when the voices are clearly different.
    static func fit(hint: Int) -> [Turn]? {
        clipLock.lock()
        let stored = clipSnapshot
        clipLock.unlock()
        let voiced = stored.compactMap { clip -> (Turn, [Float])? in
            guard let embedding = clip.embedding else { return nil }
            return (Turn(speaker: "", start: clip.start, end: clip.end), embedding)
        }
        guard !voiced.isEmpty else { return nil }
        let groups: [[Int]]
        if hint == 1 {
            groups = [Array(voiced.indices)]
        } else if hint >= 5 {
            groups = cluster(voiced, join: 0.82, stopAt: 5)
        } else {
            var current = cluster(voiced, join: 0.74, stopAt: 1)
            if current.count > hint {
                current = mergeDown(current, items: voiced, target: hint, floor: 0.66)
            } else if current.count < hint {
                current = cluster(voiced, join: 0.84, stopAt: 1)
                if current.count > hint {
                    current = mergeDown(current, items: voiced, target: hint, floor: 0.72)
                }
            }
            groups = current
        }
        return labeled(groups, voiced: voiced, stored: stored)
    }

    /// How many people the last analysis can split into. 0 before a video is analysed.
    static func speakerLimit() -> Int {
        clipLock.lock()
        defer { clipLock.unlock() }
        let usable = clipSnapshot.filter { $0.embedding != nil }.count
        return min(8, usable)
    }

    /// Rebuilds the turns for an exact person count, from the voices already heard.
    static func relabel(count: Int) -> [Turn]? {
        clipLock.lock()
        let stored = clipSnapshot
        clipLock.unlock()
        let voiced = stored.compactMap { clip -> (Turn, [Float])? in
            guard let embedding = clip.embedding else { return nil }
            return (Turn(speaker: "", start: clip.start, end: clip.end), embedding)
        }
        guard !voiced.isEmpty else { return nil }
        let target = max(1, min(count, voiced.count, 8))
        let groups = grouped(voiced, count: target)
        var labeled: [Turn] = []
        var centers: [(speaker: String, center: [Float])] = []
        for (ordinal, group) in groups.enumerated() {
            let name = "\(ordinal + 1)"
            centers.append((speaker: name, center: mean(group.map { voiced[$0].1 })))
            for index in group {
                let turn = voiced[index].0
                labeled.append(Turn(speaker: name, start: turn.start, end: turn.end))
            }
        }
        for clip in stored where clip.embedding == nil {
            let middle = (clip.start + clip.end) / 2
            let speaker = labeled.min(by: {
                abs((($0.start + $0.end) / 2) - middle) < abs((($1.start + $1.end) / 2) - middle)
            })?.speaker ?? "1"
            labeled.append(Turn(speaker: speaker, start: clip.start, end: clip.end))
        }
        publishPairs(centers)
        let isolated = merged(labeled.map {
            TimedSpeakerSegment(speakerId: $0.speaker, embedding: [], startTimeSeconds: Float($0.start), endTimeSeconds: Float($0.end), qualityScore: 1)
        })
        return isolated.isEmpty ? nil : isolated
    }

    private struct HeardClip {
        var start: Double
        var end: Double
        var embedding: [Float]?
    }

    private static let clipLock = NSLock()
    private static var clipSnapshot: [HeardClip] = []

    private static func publishHeard(_ clips: [HeardClip]) {
        clipLock.lock()
        clipSnapshot = clips
        clipLock.unlock()
    }

    /// Keeps merging the closest voices until exactly `count` people remain.
    private static func cluster(_ items: [(Turn, [Float])], join: Float, stopAt: Int) -> [[Int]] {
        var groups: [[Int]] = items.indices.map { [$0] }
        while groups.count > max(1, stopAt) {
            var bestI = 0
            var bestJ = 1
            var bestScore: Float = -2
            for left in groups.indices {
                for right in (left + 1)..<groups.count {
                    let score = weakestLink(groups[left], groups[right], items)
                    if score > bestScore {
                        bestScore = score
                        bestI = left
                        bestJ = right
                    }
                }
            }
            guard bestScore >= join, bestJ < groups.count else { break }
            groups[bestI].append(contentsOf: groups[bestJ])
            groups.remove(at: bestJ)
        }
        return groups
    }

    private static func mergeDown(_ groups: [[Int]], items: [(Turn, [Float])], target: Int, floor: Float) -> [[Int]] {
        var groups = groups
        while groups.count > max(1, target) {
            var bestI = 0
            var bestJ = min(1, groups.count - 1)
            var bestScore: Float = -2
            for left in groups.indices {
                for right in (left + 1)..<groups.count {
                    let score = weakestLink(groups[left], groups[right], items)
                    if score > bestScore {
                        bestScore = score
                        bestI = left
                        bestJ = right
                    }
                }
            }
            guard bestScore >= floor else { break }
            groups[bestI].append(contentsOf: groups[bestJ])
            groups.remove(at: bestJ)
        }
        return groups
    }

    private static func labeled(_ groups: [[Int]], voiced: [(Turn, [Float])], stored: [HeardClip]) -> [Turn]? {
        var labeled: [Turn] = []
        var centers: [(speaker: String, center: [Float])] = []
        for (ordinal, group) in groups.enumerated() {
            let name = "\(ordinal + 1)"
            centers.append((speaker: name, center: mean(group.map { voiced[$0].1 })))
            for index in group {
                let turn = voiced[index].0
                labeled.append(Turn(speaker: name, start: turn.start, end: turn.end))
            }
        }
        for clip in stored where clip.embedding == nil {
            let middle = (clip.start + clip.end) / 2
            let speaker = labeled.min(by: {
                abs((($0.start + $0.end) / 2) - middle) < abs((($1.start + $1.end) / 2) - middle)
            })?.speaker ?? "1"
            labeled.append(Turn(speaker: speaker, start: clip.start, end: clip.end))
        }
        publishPairs(centers)
        let isolated = merged(labeled.map {
            TimedSpeakerSegment(speakerId: $0.speaker, embedding: [], startTimeSeconds: Float($0.start), endTimeSeconds: Float($0.end), qualityScore: 1)
        })
        return isolated.isEmpty ? nil : isolated
    }

    private static func grouped(_ items: [(Turn, [Float])], count: Int) -> [[Int]] {
        var groups: [[Int]] = items.indices.map { [$0] }
        let target = max(1, min(count, items.count))
        while groups.count > target {
            var bestI = 0
            var bestJ = 1
            var bestScore: Float = -2
            for left in groups.indices {
                for right in (left + 1)..<groups.count {
                    let score = weakestLink(groups[left], groups[right], items)
                    if score > bestScore {
                        bestScore = score
                        bestI = left
                        bestJ = right
                    }
                }
            }
            groups[bestI].append(contentsOf: groups[bestJ])
            groups.remove(at: bestJ)
        }
        return groups
    }

    private static func speechRegions(_ samples: [Float], loose: Bool = false) -> [Turn] {
        let frame = 480
        guard samples.count > frame * 20 else { return [] }
        var energy: [Float] = []
        energy.reserveCapacity(samples.count / frame)
        var index = 0
        while index + frame <= samples.count {
            var sum: Float = 0
            for offset in 0..<frame {
                let sample = samples[index + offset]
                sum += sample * sample
            }
            energy.append((sum / Float(frame)).squareRoot())
            index += frame
        }
        let sorted = energy.sorted()
        let median = sorted[sorted.count / 2]
        let scale: Float = loose ? 1.25 : 2.2
        let gate = max(0.008, median * scale)
        var regions: [Turn] = []
        var open: Int?
        var quiet = 0
        for (frameIndex, value) in energy.enumerated() {
            if value >= gate {
                if open == nil { open = frameIndex }
                quiet = 0
            } else if open != nil {
                quiet += 1
                if quiet > 8 {
                    let stop = frameIndex - quiet
                    if let start = open, stop - start >= 16 {
                        regions.append(Turn(speaker: "", start: Double(start) * 0.03, end: Double(stop) * 0.03))
                    }
                    open = nil
                    quiet = 0
                }
            }
        }
        if let start = open, energy.count - start >= 16 {
            regions.append(Turn(speaker: "", start: Double(start) * 0.03, end: Double(energy.count) * 0.03))
        }
        if regions.isEmpty {
            let seconds = Double(samples.count) / 16_000
            var cursor = 0.0
            while cursor + 2.4 < seconds, regions.count < 8 {
                regions.append(Turn(speaker: "", start: cursor, end: min(seconds, cursor + 3.2)))
                cursor += max(3.2, seconds / 8)
            }
        }
        return regions
    }

    /// Long stretches are cut so a second person who starts talking
    /// without a long pause still gets their own embedding.
    private static func assignmentWindows(_ regions: [Turn]) -> [Turn] {
        var windows: [Turn] = []
        for region in regions {
            guard region.end - region.start > 2.4 else {
                windows.append(region)
                continue
            }
            var cursor = region.start
            while cursor < region.end - 0.05 {
                let remain = region.end - cursor
                if remain < 1.2 {
                    if let last = windows.indices.last, windows[last].start >= region.start - 0.001 {
                        windows[last].end = region.end
                    } else {
                        windows.append(Turn(speaker: "", start: cursor, end: region.end))
                    }
                    break
                }
                let width = min(1.5, remain)
                windows.append(Turn(speaker: "", start: cursor, end: cursor + width))
                cursor += width
            }
        }
        return windows
    }

    private static func probeClips(_ regions: [Turn]) -> [Turn] {
        var slices: [Turn] = []
        for region in regions where region.end - region.start >= 1.6 {
            let length = region.end - region.start
            if length <= 3.2 {
                let clip = min(3.2, length)
                let start = region.start + max(0, (length - clip) / 2)
                slices.append(Turn(speaker: "", start: start, end: start + clip))
                continue
            }
            var cursor = region.start
            while cursor + 1.6 < region.end {
                let end = min(region.end, cursor + 1.8)
                if end - cursor >= 1.6 {
                    slices.append(Turn(speaker: "", start: cursor, end: end))
                }
                cursor += 2.4
            }
        }
        if slices.count > 48 {
            let step = Double(slices.count) / 48
            slices = stride(from: 0.0, to: Double(slices.count), by: step).map { slices[min(slices.count - 1, Int($0))] }
        }
        return slices
    }

    private static func embedClip(_ window: Turn, samples: [Float], diarizer: DiarizerManager) -> [Float]? {
        let length = window.end - window.start
        guard length >= 1.2 else { return nil }
        let clip = min(3.2, length)
        let begin = window.start + max(0, (length - clip) / 2)
        let start = Int(begin * 16_000)
        let end = min(samples.count, Int((begin + clip) * 16_000))
        guard end - start >= 16_000 else { return nil }
        let audio = Array(samples[start..<end])
        guard let embedding = try? diarizer.extractSpeakerEmbedding(from: audio), embedding.count > 8 else { return nil }
        return normalize(embedding)
    }

    private static func bestMatch(_ embedding: [Float], centers: [(speaker: String, center: [Float])]) -> (speaker: String, score: Float) {
        var speaker = centers.first?.speaker ?? "1"
        var best: Float = -1
        for center in centers {
            let score = cosine(center.center, embedding)
            if score > best {
                best = score
                speaker = center.speaker
            }
        }
        return (speaker, best)
    }

    private static func identities(_ items: [(Turn, [Float])]) -> [(speaker: String, center: [Float])] {
        guard !items.isEmpty else { return [] }
        var groups: [[Int]] = items.indices.map { [$0] }
        var centers: [[Float]] = items.map(\.1)
        let join: Float = 0.74
        while groups.count > 1 {
            var bestI = 0
            var bestJ = 1
            var bestScore: Float = -1
            for left in groups.indices {
                for right in (left + 1)..<groups.count {
                    let score = weakestLink(groups[left], groups[right], items)
                    if score > bestScore {
                        bestScore = score
                        bestI = left
                        bestJ = right
                    }
                }
            }
            guard bestScore >= join else { break }
            groups[bestI].append(contentsOf: groups[bestJ])
            centers[bestI] = mean(groups[bestI].map { items[$0].1 })
            groups.remove(at: bestJ)
            centers.remove(at: bestJ)
        }
        var passes = 0
        while groups.count > 1, passes < 6 {
            passes += 1
            let durations = groups.map { group in
                group.reduce(0.0) { $0 + (items[$1].0.end - items[$1].0.start) }
            }
            guard let short = durations.enumerated().min(by: { $0.element < $1.element })?.offset,
                  durations[short] < 1.6 else { break }
            var nearest = short == 0 ? 1 : 0
            var nearestScore: Float = -1
            for other in groups.indices where other != short {
                let score = weakestLink(groups[short], groups[other], items)
                if score > nearestScore {
                    nearestScore = score
                    nearest = other
                }
            }
            if nearestScore < 0.74, durations[short] >= 0.8 { break }
            let target = min(short, nearest)
            let source = max(short, nearest)
            groups[target].append(contentsOf: groups[source])
            centers[target] = mean(groups[target].map { items[$0].1 })
            groups.remove(at: source)
            centers.remove(at: source)
        }
        return centers.enumerated().map { (speaker: "\($0.offset + 1)", center: $0.element) }
    }

    /// Lowest similarity between two groups. Two close voices stay apart
    /// unless every excerpt of one still matches every excerpt of the other.
    private static func weakestLink(_ left: [Int], _ right: [Int], _ items: [(Turn, [Float])]) -> Float {
        var worst: Float = 1
        for one in left {
            for other in right {
                worst = min(worst, cosine(items[one].1, items[other].1))
            }
        }
        return worst
    }

    private static func publishPairs(_ centers: [(speaker: String, center: [Float])]) {
        var pairs: [(String, String, Float)] = []
        for left in centers.indices {
            for right in centers.indices where right > left {
                pairs.append((centers[left].speaker, centers[right].speaker, cosine(centers[left].center, centers[right].center)))
            }
        }
        pairLock.lock()
        pairSnapshot = pairs.sorted { $0.2 > $1.2 }
        pairLock.unlock()
    }

    private static func cosine(_ left: [Float], _ right: [Float]) -> Float {
        let count = min(left.count, right.count)
        guard count > 0 else { return 0 }
        var dot: Float = 0
        for index in 0..<count { dot += left[index] * right[index] }
        return dot
    }

    private static func normalize(_ values: [Float]) -> [Float] {
        let scale = sqrt(values.reduce(0) { $0 + $1 * $1 })
        guard scale > 0 else { return values }
        return values.map { $0 / scale }
    }

    private static func mean(_ rows: [[Float]]) -> [Float] {
        guard let first = rows.first else { return [] }
        var total = [Float](repeating: 0, count: first.count)
        for row in rows {
            for index in 0..<min(total.count, row.count) { total[index] += row[index] }
        }
        let count = Float(rows.count)
        return normalize(total.map { $0 / count })
    }

    private static func modelConfiguration() -> MLModelConfiguration {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndGPU
        configuration.allowLowPrecisionAccumulationOnGPU = true
        return configuration
    }

    /// Whole-file pyannote + VBx first. The 1.5s windows are only a last resort,
    /// and only with a looser gate: the strict gate kept ~17s of a 90s conversation.
    private static func windowed(samples: [Float], models: DiarizerModels, feed: InspectFeed?) async throws -> [Turn] {
        var config = DiarizerConfig()
        config.clusteringThreshold = 0.45
        config.minSpeechDuration = 0.4
        let diarizer = DiarizerManager(config: config)
        diarizer.initialize(models: models)
        let regions = speechRegions(samples, loose: true)
        let probes = probeClips(regions)
        feed?.set(String(format: L10n.t("inspect.windows"), probes.count))
        var embedded: [(Turn, [Float])] = []
        for (index, window) in probes.enumerated() {
            try await feed?.checkpoint()
            if index % 2 == 0 {
                feed?.set(String(format: L10n.t("inspect.embed"), index + 1, probes.count))
            }
            if let embedding = embedClip(window, samples: samples, diarizer: diarizer) {
                embedded.append((window, embedding))
            }
        }
        try await feed?.checkpoint()
        feed?.set(L10n.t("inspect.cluster"))
        var centers = identities(embedded)
        var heard: [HeardClip] = []
        if centers.isEmpty {
            publishHeard(embedded.map { HeardClip(start: $0.0.start, end: $0.0.end, embedding: $0.1) })
            return []
        }
        let windows = assignmentWindows(regions)
        var labeled: [Turn] = []
        for (index, region) in windows.enumerated() {
            try await feed?.checkpoint()
            if index % 2 == 0 {
                feed?.set(String(format: L10n.t("inspect.assign"), index + 1, windows.count))
            }
            let embedding = embedClip(region, samples: samples, diarizer: diarizer)
            heard.append(HeardClip(start: region.start, end: region.end, embedding: embedding))
            let speaker: String
            if let embedding {
                let match = bestMatch(embedding, centers: centers)
                if match.score < 0.64, region.end - region.start >= 1.2, centers.count < 8 {
                    let created = "\(centers.count + 1)"
                    centers.append((speaker: created, center: embedding))
                    speaker = created
                } else {
                    speaker = match.speaker
                }
            } else if let neighbor = labeled.min(by: {
                abs((($0.start + $0.end) / 2) - ((region.start + region.end) / 2))
                    < abs((($1.start + $1.end) / 2) - ((region.start + region.end) / 2))
            }) {
                speaker = neighbor.speaker
            } else {
                speaker = centers[0].speaker
            }
            labeled.append(Turn(speaker: speaker, start: region.start, end: region.end))
        }
        publishHeard(heard)
        publishPairs(centers)
        return merged(labeled.map {
            TimedSpeakerSegment(speakerId: $0.speaker, embedding: [], startTimeSeconds: Float($0.start), endTimeSeconds: Float($0.end), qualityScore: 1)
        })
    }

    private static func spokenDuration(_ turns: [Turn]) -> Double {
        turns.reduce(0.0) { $0 + max(0, $1.end - $1.start) }
    }

    /// Rejects a timeline that is only the loud peaks. A 14s clip with one
    /// 7s voice still passes; 17s inside a 90s video does not.
    private static func covers(spoken: Double, seconds: Double) -> Bool {
        guard seconds > 0.8, spoken > 0.8 else { return false }
        let floor = min(8, seconds * 0.45)
        return spoken >= floor && spoken >= seconds * 0.35
    }

    /// Keeps each whole-file segment's real time span, with one embedding
    /// taken from its middle. fit() and the single-speaker path rebuild from this.
    private static func remember(_ turns: [Turn], samples: [Float], models: DiarizerModels, feed: InspectFeed?, seconds: Double) async -> [Turn] {
        var config = DiarizerConfig()
        config.clusteringThreshold = 0.45
        config.minSpeechDuration = 0.4
        let diarizer = DiarizerManager(config: config)
        diarizer.initialize(models: models)
        var heard: [HeardClip] = []
        var bySpeaker: [String: [[Float]]] = [:]
        for (index, turn) in turns.enumerated() {
            try? await feed?.checkpoint()
            if index % 3 == 0 {
                feed?.set(String(format: L10n.t("inspect.embed"), index + 1, turns.count))
            }
            let embedding = embedClip(turn, samples: samples, diarizer: diarizer)
            heard.append(HeardClip(start: turn.start, end: turn.end, embedding: embedding))
            if let embedding {
                bySpeaker[turn.speaker, default: []].append(embedding)
            }
        }
        publishHeard(heard)
        let centers = bySpeaker.keys.sorted { (Int($0) ?? 0) < (Int($1) ?? 0) }.compactMap { speaker -> (speaker: String, center: [Float])? in
            guard let rows = bySpeaker[speaker], !rows.isEmpty else { return nil }
            return (speaker, mean(rows))
        }
        publishPairs(centers)
        let voices = Set(turns.map(\.speaker)).count
        print(String(format: "[Mimika] whole video, %d voices, spoken %.1fs of %.1fs", voices, spokenDuration(turns), seconds))
        return turns
    }

    private static func offline(url: URL, threshold: Double) async throws -> [Turn] {
        var config = OfflineDiarizerConfig(
            clusteringThreshold: threshold,
            embeddingBatchSize: 16,
            minSegmentDuration: 0.35,
            exclusiveSegments: true
        )
        config.segmentation.batchSize = 16
        let manager = OfflineDiarizerManager(config: config)
        try await manager.prepareModels(configuration: modelConfiguration())
        let result = try await manager.process(url)
        return merged(result.segments)
    }

    private static func online(url: URL) async throws -> [Turn] {
        var config = DiarizerConfig()
        config.clusteringThreshold = 0.45
        config.minSpeechDuration = 0.4
        let models = try await DiarizerModels.downloadIfNeeded(configuration: modelConfiguration())
        let samples = try AudioConverter().resampleAudioFile(url)
        let diarizer = DiarizerManager(config: config)
        diarizer.initialize(models: models)
        return merged(try diarizer.performCompleteDiarization(samples).segments)
    }

    static func merged(_ segments: [TimedSpeakerSegment]) -> [Turn] {
        let raw = segments
            .map { Turn(speaker: $0.speakerId, start: Double($0.startTimeSeconds), end: Double($0.endTimeSeconds)) }
            .filter { $0.end > $0.start && $0.end - $0.start >= 0.25 }
            .sorted { $0.start < $1.start }
        guard !raw.isEmpty else { return [] }
        var order: [String] = []
        for item in raw where !order.contains(item.speaker) {
            order.append(item.speaker)
        }
        let labels = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($0.element, "\($0.offset + 1)") })
        let named = raw.map { item in
            Turn(speaker: labels[item.speaker] ?? item.speaker, start: item.start, end: item.end)
        }
        var collapsed = compress(named, gap: 0.45)
        if collapsed.count > 18 {
            collapsed = compress(collapsed, gap: 1.6)
        }
        let totals = Dictionary(grouping: collapsed, by: \.speaker).mapValues { turns in
            turns.reduce(0.0) { $0 + ($1.end - $1.start) }
        }
        let speakers = Set(collapsed.map(\.speaker))
        if speakers.count > 6 {
            let top = Set(totals.sorted { $0.value > $1.value }.prefix(6).map(\.key))
            collapsed = collapsed.filter { top.contains($0.speaker) }
        } else if speakers.count > 1 {
            let kept = Set(totals.filter { $0.value >= 0.9 }.keys)
            if !kept.isEmpty {
                collapsed = collapsed.filter { kept.contains($0.speaker) }
            }
        }
        return collapsed.filter { $0.end - $0.start >= 0.4 }
    }

    static func apportion(_ text: String, across turns: [Turn]) -> [String] {
        guard !turns.isEmpty else { return [] }
        let pieces = spokenClauses(text)
        guard !pieces.isEmpty else { return Array(repeating: "", count: turns.count) }
        let weights = turns.map { max(0.2, $0.end - $0.start) }
        let total = weights.reduce(0, +)
        var edges = [0.0]
        var cursor = 0.0
        for weight in weights {
            cursor += weight / total
            edges.append(cursor)
        }
        let counts = pieces.map { max(1, $0.split(whereSeparator: \.isWhitespace).count) }
        let allWords = max(1, counts.reduce(0, +))
        var buckets = Array(repeating: [String](), count: turns.count)
        var seen = 0
        for (piece, count) in zip(pieces, counts) {
            let mid = Double(seen + count / 2) / Double(allWords)
            seen += count
            var slot = turns.count - 1
            for index in 0..<turns.count where mid < edges[index + 1] {
                slot = index
                break
            }
            buckets[slot].append(piece)
        }
        for index in buckets.indices where buckets[index].isEmpty {
            guard let source = buckets.indices
                .filter({ $0 != index && buckets[$0].count > 1 || wordCount(buckets[$0]) > 14 })
                .min(by: { abs($0 - index) < abs($1 - index) }) else { continue }
            if buckets[source].count > 1 {
                buckets[index] = [buckets[source].removeLast()]
            } else if let split = splitWords(buckets[source][0]) {
                buckets[source][0] = split.0
                buckets[index] = [split.1]
            }
        }
        return buckets.map { $0.joined(separator: " ") }
    }

    private static func wordCount(_ parts: [String]) -> Int {
        parts.joined(separator: " ").split(whereSeparator: \.isWhitespace).count
    }

    private static func splitWords(_ text: String) -> (String, String)? {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard words.count > 14 else { return nil }
        let cut = words.count / 2
        return (words[..<cut].joined(separator: " "), words[cut...].joined(separator: " "))
    }

    private static func spokenClauses(_ text: String) -> [String] {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return [] }
        var clauses: [String] = []
        var current = ""
        for character in cleaned {
            current.append(character)
            if ".!?…,;:".contains(character) {
                let clause = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clause.isEmpty { clauses.append(clause) }
                current = ""
            }
        }
        let tail = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { clauses.append(tail) }
        if clauses.isEmpty { clauses = [cleaned] }
        var limited: [String] = []
        for clause in clauses {
            let words = clause.split(whereSeparator: \.isWhitespace).map(String.init)
            if words.count <= 22 {
                limited.append(clause)
                continue
            }
            var pack: [String] = []
            for word in words {
                pack.append(word)
                if pack.count >= 16 {
                    limited.append(pack.joined(separator: " "))
                    pack = []
                }
            }
            if !pack.isEmpty { limited.append(pack.joined(separator: " ")) }
        }
        return limited
    }

    private static func compress(_ turns: [Turn], gap: Double) -> [Turn] {
        var merged: [Turn] = []
        for item in turns.sorted(by: { $0.start < $1.start }) {
            if let last = merged.last, last.speaker == item.speaker, item.start - last.end <= gap {
                merged[merged.count - 1].end = max(last.end, item.end)
            } else {
                merged.append(item)
            }
        }
        return merged
    }
}
