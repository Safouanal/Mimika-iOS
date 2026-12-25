import CoreML
import FluidAudio
import Foundation

enum SpeakerSplit {
    struct Turn: Equatable, Sendable {
        var speaker: String
        var start: Double
        var end: Double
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
            var config = DiarizerConfig()
            config.clusteringThreshold = 0.45
            config.minSpeechDuration = 0.4
            let diarizer = DiarizerManager(config: config)
            diarizer.initialize(models: models)
            let samples = try AudioConverter().resampleAudioFile(url)
            let windows = speechWindows(samples)
            feed?.set(String(format: L10n.t("inspect.windows"), windows.count))
            var embedded: [(Turn, [Float])] = []
            for (index, window) in windows.enumerated() {
                try await feed?.checkpoint()
                if index % 2 == 0 {
                    feed?.set(String(format: L10n.t("inspect.embed"), index + 1, windows.count))
                }
                let start = Int(window.start * 16_000)
                let end = min(samples.count, Int(window.end * 16_000))
                guard end - start >= 16_000 * 2 else { continue }
                let clip = Array(samples[start..<end])
                guard let embedding = try? diarizer.extractSpeakerEmbedding(from: clip), embedding.count > 8 else { continue }
                embedded.append((window, normalize(embedding)))
            }
            try await feed?.checkpoint()
            feed?.set(L10n.t("inspect.cluster"))
            let clustered = cluster(embedded)
            if Set(clustered.map(\.speaker)).count >= 2 {
                return clustered
            }
            feed?.set(L10n.t("inspect.backup"))
            if let backup = try? await offline(url: url, threshold: 0.28),
               Set(backup.map(\.speaker)).count > Set(clustered.map(\.speaker)).count {
                return backup
            }
            if !clustered.isEmpty { return clustered }
            return (try? await offline(url: url, threshold: 0.4)) ?? []
        }.value
    }

    static func turns(from url: URL) async throws -> [Turn] {
        try await separate(url: url)
    }

    private static func speechWindows(_ samples: [Float]) -> [Turn] {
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
        let gate = max(0.008, median * 2.2)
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
        var slices: [Turn] = []
        for region in regions {
            var cursor = region.start
            while cursor + 2.4 <= region.end && slices.count < 28 {
                slices.append(Turn(speaker: "", start: cursor, end: min(region.end, cursor + 3.2)))
                cursor += 3.2
            }
        }
        if slices.isEmpty {
            let seconds = Double(samples.count) / 16_000
            var cursor = 0.0
            while cursor + 2.4 < seconds, slices.count < 12 {
                slices.append(Turn(speaker: "", start: cursor, end: min(seconds, cursor + 3.2)))
                cursor += max(3.2, seconds / 8)
            }
        }
        if slices.count > 24 {
            let step = Double(slices.count) / 24
            slices = stride(from: 0.0, to: Double(slices.count), by: step).map { slices[min(slices.count - 1, Int($0))] }
        }
        return slices
    }

    private static func cluster(_ items: [(Turn, [Float])]) -> [Turn] {
        guard !items.isEmpty else { return [] }
        var groups: [[Int]] = []
        var centers: [[Float]] = []
        for (index, item) in items.enumerated() {
            let match = centers.enumerated().max { cosine($0.element, item.1) < cosine($1.element, item.1) }
            if let match, cosine(match.element, item.1) >= 0.72 {
                groups[match.offset].append(index)
                centers[match.offset] = mean(groups[match.offset].map { items[$0].1 })
            } else {
                groups.append([index])
                centers.append(item.1)
            }
        }
        if groups.count == 1, items.count >= 2 {
            var lowest: Float = 1
            var pair = (0, 1)
            for left in items.indices {
                for right in items.indices where right > left {
                    let score = cosine(items[left].1, items[right].1)
                    if score < lowest {
                        lowest = score
                        pair = (left, right)
                    }
                }
            }
            if lowest < 0.62 {
                var seeds = [pair.0, pair.1]
                if items.count >= 4 {
                    let third = items.indices.max { index, other in
                        min(cosine(items[index].1, items[seeds[0]].1), cosine(items[index].1, items[seeds[1]].1))
                            > min(cosine(items[other].1, items[seeds[0]].1), cosine(items[other].1, items[seeds[1]].1))
                    }
                    if let third, min(cosine(items[third].1, items[seeds[0]].1), cosine(items[third].1, items[seeds[1]].1)) < 0.55 {
                        seeds.append(third)
                    }
                }
                groups = Array(repeating: [], count: seeds.count)
                for index in items.indices {
                    let best = seeds.enumerated().max { cosine(items[$0.element].1, items[index].1) < cosine(items[$1.element].1, items[index].1) }
                    groups[best?.offset ?? 0].append(index)
                }
                groups.removeAll { $0.isEmpty }
            }
        }
        var labeled: [Turn] = []
        for (offset, group) in groups.enumerated() {
            for index in group {
                var turn = items[index].0
                turn.speaker = "\(offset + 1)"
                labeled.append(turn)
            }
        }
        return merged(labeled.map {
            TimedSpeakerSegment(speakerId: $0.speaker, embedding: [], startTimeSeconds: Float($0.start), endTimeSeconds: Float($0.end), qualityScore: 1)
        })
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
        configuration.computeUnits = .all
        configuration.allowLowPrecisionAccumulationOnGPU = true
        return configuration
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
            let kept = Set(totals.filter { $0.value >= 0.7 }.keys)
            if !kept.isEmpty {
                collapsed = collapsed.filter { kept.contains($0.speaker) }
            }
        }
        return collapsed.filter { $0.end - $0.start >= 0.4 }
    }

    static func apportion(_ text: String, across turns: [Turn]) -> [String] {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !turns.isEmpty else { return [] }
        if words.isEmpty { return Array(repeating: "", count: turns.count) }
        let weights = turns.map { max(0.2, $0.end - $0.start) }
        let total = weights.reduce(0, +)
        var counts = weights.map { Int((Double(words.count) * $0 / total).rounded()) }
        var drift = words.count - counts.reduce(0, +)
        var index = 0
        while drift != 0 && index < counts.count * 6 {
            let slot = index % counts.count
            if drift > 0 {
                counts[slot] += 1
                drift -= 1
            } else if counts[slot] > 0 {
                counts[slot] -= 1
                drift += 1
            }
            index += 1
        }
        var cursor = 0
        return counts.map { count in
            let end = min(words.count, cursor + max(0, count))
            let slice = words[cursor..<end]
            cursor = end
            return slice.joined(separator: " ")
        }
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
