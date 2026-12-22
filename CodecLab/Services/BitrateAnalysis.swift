// BitrateAnalysis.swift
// Classificazione CBR/VBR delle tracce audio e video sui primi 60 secondi del file,
// dalle dimensioni dei pacchetti letti con FFprobe.
// - MP1/MP2/MP3: ogni pacchetto è un frame, e la sua dimensione dipende solo dal bitrate.
// - Altri codec: stima statistica in finestre di 5 secondi.

import Foundation

/// La classificazione del bitrate delle tracce audio e video come costante (CBR) o variabile (VBR),
/// sui primi 60 secondi del file.
///
/// Si legge una sola volta l'elenco dei pacchetti, con dimensione e istante di ciascuno:
/// - MP1, MP2 e MP3: ogni pacchetto è un frame, e a bitrate costante i frame hanno tutti la stessa
///   dimensione, salvo il byte di riempimento (vedi ``mpegAudioMode(codecName:frameSizes:)``);
/// - tutti gli altri codec: si stima dalla variabilità del bitrate, in finestre di 5 secondi.
extension FFprobeService {
    /// La parte iniziale del file che si analizza, in secondi.
    private static let bitrateSampleDurationSeconds = 60.0
    /// La durata di ogni finestra della stima statistica, in secondi.
    private static let bitrateWindowDurationSeconds = 5.0
    /// I frame MPEG Audio che servono per decidere: con meno, la traccia resta alla stima.
    private static let minimumMPEGAudioFrames = 10

    /// Analizza il bitrate dei primi 60 secondi di ogni traccia audio e video.
    ///
    /// - Parameters:
    ///   - mediaURL: Il file da analizzare.
    ///   - streams: Le tracce del file, lette da ``probe(_:)``.
    /// - Returns: L'analisi di ogni traccia audio e video, per indice di traccia.
    /// - Throws: Un errore se FFprobe non riesce a leggere i pacchetti.
    func analyzeBitrate(
        _ mediaURL: URL,
        streams: [FFprobeStream]
    ) async throws -> [Int: StreamBitrateAnalysis] {
        let eligibleStreams = streams.filter {
            ($0.codecType == "video" || $0.codecType == "audio") && $0.index != nil
        }
        let eligibleIndexes = Set(eligibleStreams.compactMap(\.index))

        guard !eligibleIndexes.isEmpty else { return [:] }

        let arguments = [
            "-hide_banner",
            "-loglevel", "error",
            "-read_intervals", "%+\(Int(Self.bitrateSampleDurationSeconds))",
            "-show_packets",
            "-show_entries", "packet=stream_index,size,pts_time,dts_time,duration_time",
            "-of", "compact=p=0:nk=0",
            mediaURL.path
        ]

        let result = try await FFmpegProcessRunner.run(
            executableURL: MediaToolPaths.ffprobe,
            arguments: arguments
        )

        var packetsByStream: [Int: [FFprobePacketSample]] = [:]

        for line in result.outputText.split(whereSeparator: \.isNewline) {
            var fields: [String: String] = [:]

            for field in line.split(separator: "|", omittingEmptySubsequences: true) {
                guard let separator = field.firstIndex(of: "=") else { continue }
                let key = String(field[..<separator])
                let value = String(field[field.index(after: separator)...])
                fields[key] = value
            }

            guard
                let streamIndex = fields["stream_index"].flatMap(Int.init),
                eligibleIndexes.contains(streamIndex),
                let packetSize = fields["size"].flatMap(Int64.init),
                packetSize >= 0,
                let timestamp = fields["dts_time"].flatMap(Double.init)
                    ?? fields["pts_time"].flatMap(Double.init),
                timestamp.isFinite
            else {
                continue
            }

            let packetDuration = fields["duration_time"]
                .flatMap(Double.init)
                .flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 0

            packetsByStream[streamIndex, default: []].append(
                FFprobePacketSample(
                    timestamp: timestamp,
                    duration: packetDuration,
                    sizeBytes: packetSize
                )
            )
        }

        var analyses: [Int: StreamBitrateAnalysis] = [:]

        for stream in eligibleStreams {
            guard let streamIndex = stream.index else { continue }

            guard let packets = packetsByStream[streamIndex], !packets.isEmpty else {
                analyses[streamIndex] = StreamBitrateAnalysis(
                    streamIndex: streamIndex,
                    mode: .undetermined,
                    classificationMethod: .estimated,
                    averageBitRateBitsPerSecond: nil,
                    sampledDurationSeconds: 0,
                    coefficientOfVariation: nil,
                    analyzedWindowCount: 0,
                    analyzedFrameCount: 0
                )
                continue
            }

            var analysis = Self.makeBitrateAnalysis(
                streamIndex: streamIndex,
                packets: packets,
                codecType: stream.codecType
            )

            // MP1, MP2 e MP3: la modalità si legge dalle dimensioni dei frame, senza stima.
            if let codecName = stream.codecName,
               let mode = Self.mpegAudioMode(codecName: codecName, frameSizes: packets.map(\.sizeBytes)) {
                analysis = StreamBitrateAnalysis(
                    streamIndex: streamIndex,
                    mode: mode,
                    classificationMethod: .direct,
                    averageBitRateBitsPerSecond: analysis.averageBitRateBitsPerSecond,
                    sampledDurationSeconds: analysis.sampledDurationSeconds,
                    coefficientOfVariation: nil,
                    analyzedWindowCount: 0,
                    analyzedFrameCount: packets.count
                )
            }

            analyses[streamIndex] = analysis
        }

        return analyses
    }

    // MARK: - MPEG Audio

    /// La modalità del bitrate di una traccia MP1, MP2 o MP3, dalle dimensioni dei suoi frame.
    ///
    /// La dimensione di un frame MPEG Audio dipende dal bitrate, dalla frequenza di campionamento
    /// e da un'unità di riempimento facoltativa (1 byte per Layer II e III, 4 per Layer I), che
    /// l'encoder aggiunge ad alcuni frame per tenere esatto il bitrate. Quindi, a bitrate costante,
    /// le dimensioni differiscono al più di quell'unità; se differiscono di più, il bitrate cambia.
    ///
    /// - Parameters:
    ///   - codecName: Il codec secondo FFprobe ("mp1", "mp2", "mp3"…).
    ///   - frameSizes: Le dimensioni dei pacchetti, in byte (un pacchetto per frame).
    /// - Returns: CBR o VBR; `nil` se il codec non è MPEG Audio o i frame sono troppo pochi.
    static func mpegAudioMode(codecName: String, frameSizes: [Int64]) -> StreamBitrateMode? {
        let paddingBytes: Int64

        switch codecName.lowercased() {
        case "mp1": paddingBytes = 4
        case "mp2", "mp3": paddingBytes = 1
        default: return nil
        }

        guard frameSizes.count >= minimumMPEGAudioFrames,
              let smallest = frameSizes.min(), let largest = frameSizes.max() else {
            return nil
        }

        return largest - smallest <= paddingBytes ? .constant : .variable
    }

    // MARK: - Calcolo della stima bitrate

    /// Stima la modalità del bitrate dalla variabilità dei pacchetti.
    ///
    /// Il bitrate viene calcolato in finestre di 5 secondi, escluse la prima e l'ultima perché
    /// potrebbero essere parziali. La traccia è considerata a bitrate costante se il coefficiente
    /// di variazione non supera 0,08 per l'audio o 0,18 per il video, che ha i picchi dei
    /// fotogrammi I. Servono almeno 4 finestre.
    ///
    /// - Parameters:
    ///   - streamIndex: L'indice della traccia.
    ///   - packets: I pacchetti della traccia.
    ///   - codecType: "audio" o "video".
    /// - Returns: L'analisi stimata.
    private static func makeBitrateAnalysis(
        streamIndex: Int,
        packets: [FFprobePacketSample],
        codecType: String?
    ) -> StreamBitrateAnalysis {
        let sortedPackets = packets.sorted { $0.timestamp < $1.timestamp }
        let firstTimestamp = sortedPackets.first?.timestamp ?? 0
        let lastTimestamp = sortedPackets.reduce(firstTimestamp) {
            max($0, $1.timestamp + $1.duration)
        }
        let sampledDuration = max(0, lastTimestamp - firstTimestamp)
        let totalBytes = sortedPackets.reduce(Int64(0)) { $0 + $1.sizeBytes }

        let averageBitRate: Int64? = sampledDuration > 0
            ? Int64((Double(totalBytes) * 8 / sampledDuration).rounded())
            : nil

        // Escludiamo la prima e l'ultima finestra perché potrebbero essere
        // parziali. Le finestre interne sono tutte di 5 secondi.
        let bucketIndexes = sortedPackets.map {
            Int(floor(($0.timestamp - firstTimestamp) / bitrateWindowDurationSeconds))
        }
        let lastBucket = bucketIndexes.max() ?? 0
        var bytesByBucket: [Int: Int64] = [:]

        for (packet, bucket) in zip(sortedPackets, bucketIndexes) {
            bytesByBucket[bucket, default: 0] += packet.sizeBytes
        }

        var windowBitrates: [Double] = []
        if lastBucket > 1 {
            for bucket in 1..<lastBucket {
                let bytes = bytesByBucket[bucket, default: 0]
                let rate = Double(bytes) * 8 / bitrateWindowDurationSeconds
                windowBitrates.append(rate)
            }
        }

        let mean = windowBitrates.isEmpty
            ? 0
            : windowBitrates.reduce(0, +) / Double(windowBitrates.count)

        let coefficientOfVariation: Double? = {
            guard windowBitrates.count >= 4, mean > 0 else { return nil }
            let variance = windowBitrates.reduce(0.0) {
                $0 + (($1 - mean) * ($1 - mean))
            } / Double(windowBitrates.count)
            return sqrt(variance) / mean
        }()

        let mode: StreamBitrateMode
        if let coefficientOfVariation {
            // Il video tollera una dispersione maggiore per i picchi dei frame
            // intra; l'audio CBR tende invece ad avere pacchetti più regolari.
            let threshold = codecType == "audio" ? 0.08 : 0.18
            mode = coefficientOfVariation <= threshold ? .constant : .variable
        } else {
            mode = .undetermined
        }

        return StreamBitrateAnalysis(
            streamIndex: streamIndex,
            mode: mode,
            classificationMethod: .estimated,
            averageBitRateBitsPerSecond: averageBitRate,
            sampledDurationSeconds: sampledDuration,
            coefficientOfVariation: coefficientOfVariation,
            analyzedWindowCount: windowBitrates.count,
            analyzedFrameCount: 0
        )
    }
}

/// Un pacchetto letto con `ffprobe -show_packets`.
private struct FFprobePacketSample: Sendable {
    /// L'istante del pacchetto, in secondi.
    let timestamp: Double
    /// La durata del pacchetto, in secondi (0 se non è nota).
    let duration: Double
    /// La dimensione del pacchetto, in byte.
    let sizeBytes: Int64
}
