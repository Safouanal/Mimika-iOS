import CoreML
import FluidAudio
import Foundation

enum SpeakerSplit {
    struct Turn: Equatable, Sendable {
        var speaker: String
        var start: Double
        var end: Double
    }

    static func turns(from url: URL) async throws -> [Turn] {
        try await Task.detached(priority: .userInitiated) {
            let first = try? await Self.offline(url: url, threshold: 0.45)
            let firstTurns = first ?? []
            let count = Set(firstTurns.map(\.speaker)).count
            if count >= 2 { return firstTurns }
            if let stricter = try? await Self.offline(url: url, threshold: 0.30),
               Set(stricter.map(\.speaker)).count > count, !stricter.isEmpty {
                return stricter
            }
            if !firstTurns.isEmpty { return firstTurns }
            return try await Self.online(url: url)
        }.value
    }

    private static func modelConfiguration() -> MLModelConfiguration {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndGPU
        return configuration
    }

    private static func offline(url: URL, threshold: Double) async throws -> [Turn] {
        var config = OfflineDiarizerConfig(
            clusteringThreshold: threshold,
            embeddingBatchSize: 8,
            minSegmentDuration: 0.35,
            exclusiveSegments: true
        )
        config.segmentation.batchSize = 4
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
