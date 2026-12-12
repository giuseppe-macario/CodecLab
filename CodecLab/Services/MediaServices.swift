// MediaServices.swift
// Tutto ciò che l'app chiede a FFmpeg e FFprobe, in un solo protocollo: l'app usa i servizi veri
// (FFmpegServices), i test dei suoi flussi (serie, ricodifica, rimozione) un servizio finto.

import Foundation

/// Le operazioni che eseguono FFmpeg o FFprobe, usate da ``AppViewModel`` e ``JobFactory``.
///
/// Esiste per un solo motivo: provare i flussi dell'app senza avviare FFmpeg. L'implementazione vera
/// (``FFmpegServices``) si limita a chiamare i servizi che fanno il lavoro.
@MainActor
protocol MediaServices {
    /// Verifica FFmpeg, FFprobe e i loro componenti (``MediaToolService``).
    func checkTools() async throws -> MediaToolStatus

    /// Formato e tracce di un file (``FFprobeService``).
    func probe(_ url: URL) async throws -> FFprobeDocument
    /// Il bitrate (costante o variabile) di ogni traccia, sui primi 60 secondi.
    func analyzeBitrate(_ url: URL, streams: [FFprobeStream]) async throws -> [Int: StreamBitrateAnalysis]
    /// Il tipo di ogni fotogramma della prima traccia video.
    func frameTypes(_ url: URL, processControl: FFmpegProcessControl) async throws -> [String]

    /// SI e TI del video (``SpatialTemporalInfo``).
    func spatialTemporal(_ url: URL, processControl: FFmpegProcessControl) async throws -> SpatialTemporalSummary
    /// Il bitrate della codifica di prova, in kb/s (``ComplexityProbe``).
    func referenceBitrateKbps(_ url: URL, start: Double, duration: Double, processControl: FFmpegProcessControl) async throws -> Double

    /// La codifica video di un esperimento (``EncodingService``).
    func encodeVideo(
        settings: EncodingSettings,
        sourceURL: URL,
        outputURL: URL,
        processControl: FFmpegProcessControl,
        elapsedDuration: () -> TimeInterval,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> EncodingServiceOutput

    /// La codifica audio di un esperimento audio (``AudioEncodingService``).
    func encodeAudio(
        _ experiment: AudioExperiment,
        sourceURL: URL,
        outputURL: URL,
        processControl: FFmpegProcessControl,
        elapsedDuration: () -> TimeInterval,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> (bookmark: Data, info: AudioOutputInfo)

    /// L'analisi della qualità di un esperimento codificato (``QualityAnalysisService``).
    func analyzeQuality(
        experiment: EncodingExperiment,
        sourceURL: URL,
        outputURL: URL,
        processControl: FFmpegProcessControl,
        elapsedDuration: () -> TimeInterval,
        onStage: (String) -> Void,
        onVMAFStarted: (_ isProgressDeterminate: Bool) -> Void,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> QualityAnalysisOutput

    /// Un fotogramma come immagine PNG.
    func extractFrame(from url: URL, index: Int, clip: ClipRange?) async throws -> Data
}

/// I servizi veri, che eseguono FFmpeg e FFprobe.
///
/// Ogni metodo chiama il servizio indicato nella documentazione del protocollo, senza aggiungere altro.
struct FFmpegServices: MediaServices {
    func checkTools() async throws -> MediaToolStatus {
        try await MediaToolService().check()
    }

    func probe(_ url: URL) async throws -> FFprobeDocument {
        try await FFprobeService().probe(url)
    }

    func analyzeBitrate(_ url: URL, streams: [FFprobeStream]) async throws -> [Int: StreamBitrateAnalysis] {
        try await FFprobeService().analyzeBitrate(url, streams: streams)
    }

    func frameTypes(_ url: URL, processControl: FFmpegProcessControl) async throws -> [String] {
        try await FFprobeService().frameTypes(url, processControl: processControl)
    }

    func spatialTemporal(_ url: URL, processControl: FFmpegProcessControl) async throws -> SpatialTemporalSummary {
        try await SpatialTemporalInfo.measure(sourceURL: url, processControl: processControl)
    }

    func referenceBitrateKbps(_ url: URL, start: Double, duration: Double, processControl: FFmpegProcessControl) async throws -> Double {
        try await ComplexityProbe.referenceBitrateKbps(sourceURL: url, start: start, duration: duration, processControl: processControl)
    }

    func encodeVideo(
        settings: EncodingSettings,
        sourceURL: URL,
        outputURL: URL,
        processControl: FFmpegProcessControl,
        elapsedDuration: () -> TimeInterval,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> EncodingServiceOutput {
        try await EncodingService().encode(
            settings: settings,
            sourceURL: sourceURL,
            outputURL: outputURL,
            processControl: processControl,
            elapsedDuration: elapsedDuration,
            onProgress: onProgress
        )
    }

    func encodeAudio(
        _ experiment: AudioExperiment,
        sourceURL: URL,
        outputURL: URL,
        processControl: FFmpegProcessControl,
        elapsedDuration: () -> TimeInterval,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> (bookmark: Data, info: AudioOutputInfo) {
        try await AudioEncodingService().encode(
            experiment,
            sourceURL: sourceURL,
            outputURL: outputURL,
            processControl: processControl,
            elapsedDuration: elapsedDuration,
            onProgress: onProgress
        )
    }

    func analyzeQuality(
        experiment: EncodingExperiment,
        sourceURL: URL,
        outputURL: URL,
        processControl: FFmpegProcessControl,
        elapsedDuration: () -> TimeInterval,
        onStage: (String) -> Void,
        onVMAFStarted: (_ isProgressDeterminate: Bool) -> Void,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> QualityAnalysisOutput {
        try await QualityAnalysisService().analyze(
            experiment: experiment,
            sourceURL: sourceURL,
            outputURL: outputURL,
            processControl: processControl,
            elapsedDuration: elapsedDuration,
            onStage: onStage,
            onVMAFStarted: onVMAFStarted,
            onProgress: onProgress
        )
    }

    func extractFrame(from url: URL, index: Int, clip: ClipRange?) async throws -> Data {
        try await QualityAnalysisService.extractFrame(from: url, index: index, clip: clip)
    }
}
