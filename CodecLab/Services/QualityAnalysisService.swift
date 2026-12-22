// QualityAnalysisService.swift
// Confronta il video codificato con l'originale: conteggio dei fotogrammi,
// distribuzione I/P/B e metriche VMAF, PSNR e SSIM calcolate da libvmaf.

import Foundation

/// Il risultato di un'analisi appena conclusa: il riepilogo da salvare nell'elenco delle analisi
/// e i valori di ogni fotogramma, da salvare a parte.
struct QualityAnalysisOutput {
    /// Il riepilogo dell'analisi.
    let result: VideoQualityAnalysisResult
    /// I valori di ogni fotogramma.
    let frames: AnalysisFrameData
}

/// L'analisi della qualità: il confronto del video codificato con l'originale, fotogramma per fotogramma.
///
/// Conta i fotogrammi dei due video, legge i tipi e le dimensioni dei fotogrammi codificati e calcola
/// con libvmaf le tre metriche: VMAF, PSNR della luminanza e SSIM. Il modello VMAF e l'eventuale
/// ingrandimento dipendono dalla risoluzione (vedi ``VMAFPlan``). Estrae anche i singoli fotogrammi
/// per il confronto visivo.
struct QualityAnalysisService {

    /// Analizza la qualità di un esperimento codificato.
    ///
    /// I video che stanno dentro il formato 1080p vengono ingranditi fino a riempirlo prima del VMAF,
    /// come richiede il modello VMAF v1 a 3H; i video 4K usano il modello v1 per il 4K.
    /// Il VMAF si calcola a 10 bit; PSNR e SSIM restano sempre alla risoluzione originale.
    ///
    /// - Parameters:
    ///   - experiment: L'esperimento da analizzare.
    ///   - sourceURL: Il file originale.
    ///   - outputURL: Il file codificato.
    ///   - processControl: Il controllo per pausa e annullamento, valido per tutti i processi dell'analisi.
    ///   - elapsedDuration: Restituisce il tempo di lavoro trascorso, escluse le pause.
    ///   - onStage: Chiamata all'inizio di ogni fase, con la descrizione da mostrare.
    ///   - onVMAFStarted: Chiamata all'inizio del calcolo VMAF, il passaggio più lungo;
    ///     indica se l'avanzamento sarà misurabile.
    ///   - onProgress: Chiamata con l'avanzamento del calcolo VMAF (0–1), da un thread secondario.
    /// - Returns: Il riepilogo e i valori di ogni fotogramma.
    /// - Throws: ``AppError`` se un file non ha video o se FFmpeg fallisce;
    ///   `CancellationError` se l'analisi viene annullata.
    func analyze(
        experiment: EncodingExperiment,
        sourceURL: URL,
        outputURL: URL,
        processControl: FFmpegProcessControl,
        elapsedDuration: () -> TimeInterval,
        onStage: (String) -> Void,
        onVMAFStarted: (_ isProgressDeterminate: Bool) -> Void,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> QualityAnalysisOutput {
        onStage("Lettura delle informazioni video…")

        let probeService = FFprobeService()
        let sourceDocument = try await probeService.probe(sourceURL)
        let outputDocument = try await probeService.probe(outputURL)

        guard let sourceVideo = sourceDocument.videoStream,
              let outputVideo = outputDocument.videoStream else {
            throw AppError("Impossibile trovare la traccia video originale o codificata.")
        }

        let clip = experiment.settings.clip

        // Con uno spezzone, i fotogrammi del file originale intero non sono un termine di confronto.
        var originalFrameCount: Int?

        if clip == nil {
            onStage("Conteggio dei fotogrammi originali…")
            originalFrameCount = Int(sourceVideo.frameCount ?? "")

            // Non tutti i contenitori dichiarano il numero di fotogrammi: allora si contano (lento).
            if originalFrameCount == nil {
                originalFrameCount = try await probeService.countVideoFrames(sourceURL, processControl: processControl)
            }
        }

        onStage("Rilevamento fotogrammi I/P/B…")
        // Facoltative: se non riescono, l'analisi prosegue senza tipi e dimensioni dei fotogrammi.
        // `try?` però nasconderebbe anche l'annullamento, che quindi si controlla subito dopo.
        let frameTypes = try? await probeService.frameTypes(outputURL, processControl: processControl)
        try Task.checkCancellation()

        let frameTypeSummary = frameTypes.map(VideoFrameTypeSummary.init(frameTypes:))

        onStage("Lettura delle dimensioni dei fotogrammi…")
        let frameSizes = try? await probeService.frameSizes(outputURL, processControl: processControl)
        try Task.checkCancellation()

        var outputFrameCount = Int(outputVideo.frameCount ?? "")

        // Se il contenitore non lo dichiara, il conteggio della scansione I/P/B evita
        // una seconda decodifica completa.
        if outputFrameCount == nil || outputFrameCount == 0,
           let total = frameTypeSummary?.totalFrames, total > 0 {
            outputFrameCount = total
        }

        if outputFrameCount == nil {
            outputFrameCount = try await probeService.countVideoFrames(outputURL, processControl: processControl)
        }

        let plan = VMAFPlan.forVideo(width: outputVideo.width, height: outputVideo.height)

        onStage(plan.model == VMAFPlan.model4K ? "Analisi VMAF (modello 4K), PSNR e SSIM…" : "Analisi VMAF, PSNR e SSIM…")
        let duration = clip?.durationSeconds ?? sourceDocument.format?.durationSeconds
        // Senza durata non si può calcolare la percentuale: la barra resta indeterminata.
        onVMAFStarted(duration.map { $0.isFinite && $0 > 0 } ?? false)

        let report = try await Self.runVMAF(
            referenceURL: sourceURL,
            referenceClip: clip,
            distortedURL: outputURL,
            pixelFormat: experiment.settings.analysisPixelFormat,
            plan: plan,
            durationSeconds: duration,
            processControl: processControl,
            onProgress: onProgress
        )

        let result = VideoQualityAnalysisResult(
            experiment: experiment,
            report: report,
            plan: plan,
            originalFrameCount: originalFrameCount,
            outputFrameCount: outputFrameCount,
            analysisDurationSeconds: elapsedDuration(),
            outputFileSizeBytes: outputDocument.format?.sizeBytes
                ?? experiment.outputInfo?.fileSizeBytes,
            videoBitrateBitsPerSecond: outputVideo.bitRateBitsPerSecond
                ?? experiment.outputInfo?.videoBitrateBitsPerSecond,
            frameTypeSummary: (frameTypeSummary?.totalFrames ?? 0) > 0 ? frameTypeSummary : nil,
            framesPerSecond: outputVideo.frameRate
        )

        let frames = AnalysisFrameData(
            vmafPerFrame: report.vmafPerFrame,
            frameSizes: frameSizes.flatMap { $0.isEmpty ? nil : $0 },
            frameTypes: frameTypes.flatMap { $0.isEmpty ? nil : $0.joined() }
        )

        return QualityAnalysisOutput(result: result, frames: frames)
    }

    // MARK: - VMAF

    /// Esegue libvmaf e legge i rapporti JSON prodotti.
    ///
    /// - Senza ingrandimento: un solo calcolo a 10 bit, con VMAF, PSNR e SSIM. Per i video a 8 bit
    ///   la conversione a 10 bit lascia PSNR e SSIM in pratica invariati.
    /// - Con ingrandimento: i due video vengono sdoppiati nello stesso passaggio;
    ///   una copia ingrandita e portata a 10 bit serve per il VMAF, l'altra (originale) per PSNR e SSIM.
    ///
    /// Con il modello 4K il calcolo è unico, come senza ingrandimento.
    ///
    /// - Parameters:
    ///   - referenceURL: Il file originale.
    ///   - referenceClip: Lo spezzone dell'originale da confrontare; `nil` per il file intero.
    ///   - distortedURL: Il file codificato.
    ///   - pixelFormat: Il formato dei pixel del confronto alla risoluzione originale (PSNR e SSIM).
    ///   - plan: Il modello VMAF e l'eventuale ingrandimento.
    ///   - durationSeconds: La durata da analizzare, per l'avanzamento.
    ///   - processControl: Il controllo per pausa e annullamento.
    ///   - onProgress: Chiamata con l'avanzamento (0–1).
    /// - Returns: Il rapporto, con il VMAF dal calcolo ingrandito se c'è.
    /// - Throws: ``AppError`` se FFmpeg fallisce o non produce un rapporto valido.
    private static func runVMAF(
        referenceURL: URL,
        referenceClip: ClipRange?,
        distortedURL: URL,
        pixelFormat: String,
        plan: VMAFPlan,
        durationSeconds: Double?,
        processControl: FFmpegProcessControl,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> VMAFReport {
        let temporaryDirectory = FileManager.default.temporaryDirectory
        let vmafReportURL = temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("json")
        let nativeReportURL = temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("json")

        defer {
            try? FileManager.default.removeItem(at: vmafReportURL)
            try? FileManager.default.removeItem(at: nativeReportURL)
        }

        // Lascia un processore libero per il sistema.
        // Un solo modello, quindi nessun ":" da proteggere dentro il valore di "model"
        // (con più modelli andrebbe scritto "\\:", perché il grafo dei filtri ne toglie uno).
        let threadCount = max(1, ProcessInfo.processInfo.activeProcessorCount - 1)
        let model = "model=version=\(plan.model):n_threads=\(threadCount)"
        // Il VMAF v1 va calcolato a 10 bit: la conversione avviene dopo l'eventuale ingrandimento.
        let toVMAFPrecision = "format=\(VMAFPlan.pixelFormat)"

        // Entrambi i video vengono portati allo stesso formato dei pixel (libvmaf lo richiede)
        // e ripartono da zero, così i fotogrammi vengono confrontati in ordine.
        let prepare = "format=\(pixelFormat),settb=AVTB,setpts=PTS-STARTPTS"

        let filter: String
        let outputs: [String]

        // Nel grafo dei filtri l'ingresso 0 è il video codificato e l'1 l'originale: libvmaf vuole
        // prima il video da valutare ("distorted") e poi quello di riferimento.
        let upscaleScale = plan.scaleFilter

        if let upscaleScale {
            // Ogni video viene sdoppiato: una copia ingrandita per il VMAF, l'altra intatta
            // per PSNR e SSIM. Due uscite nulle, perché interessano solo i rapporti JSON.
            filter = """
            [0:v]\(prepare),split=2[dist][distNative];\
            [1:v]\(prepare),split=2[ref][refNative];\
            [dist]\(upscaleScale),\(toVMAFPrecision)[distHD];\
            [ref]\(upscaleScale),\(toVMAFPrecision)[refHD];\
            [distHD][refHD]libvmaf=log_fmt=json:log_path=\(vmafReportURL.path):\(model)[vmafOut];\
            [distNative][refNative]libvmaf=log_fmt=json:log_path=\(nativeReportURL.path):\(model):feature=name=psnr|name=float_ssim[nativeOut]
            """
            outputs = ["-map", "[vmafOut]", "-f", "null", "-", "-map", "[nativeOut]", "-f", "null", "-"]
        } else {
            // Un solo calcolo, a 10 bit: VMAF, PSNR e SSIM alla risoluzione originale.
            filter = """
            [0:v]\(prepare),\(toVMAFPrecision)[dist];\
            [1:v]\(prepare),\(toVMAFPrecision)[ref];\
            [dist][ref]libvmaf=log_fmt=json:log_path=\(vmafReportURL.path):\(model):feature=name=psnr|name=float_ssim
            """
            outputs = ["-an", "-f", "null", "-"]    // Nessun file prodotto: interessa solo il rapporto.
        }

        _ = try await FFmpegProcessRunner.run(
            executableURL: MediaToolPaths.ffmpeg,
            arguments: [
                "-hide_banner",
                "-loglevel", "error",
                "-i", distortedURL.path
            ]
            // Se la codifica usa uno spezzone, l'originale va letto dallo stesso punto.
            + (referenceClip?.inputArguments ?? [])
            + [
                "-i", referenceURL.path,
                "-lavfi", filter,
                "-progress", "pipe:1",
                "-nostats"
            ]
            + outputs,
            durationSeconds: durationSeconds,
            processControl: processControl,
            onProgress: onProgress
        )

        let vmafReport = try readReport(at: vmafReportURL)

        guard upscaleScale != nil else {
            return vmafReport
        }

        // VMAF (per fotogramma e media) dal calcolo a 1080p, PSNR e SSIM da quello originale.
        let nativeReport = try readReport(at: nativeReportURL)

        return VMAFReport(
            comparedFrameCount: vmafReport.comparedFrameCount,
            vmafPerFrame: vmafReport.vmafPerFrame,
            pooledMetrics: QualityMetricSummary(
                vmaf: vmafReport.pooledMetrics.vmaf,
                psnrY: nativeReport.pooledMetrics.psnrY,
                ssim: nativeReport.pooledMetrics.ssim
            )
        )
    }

    /// Legge un rapporto JSON di libvmaf.
    ///
    /// - Parameter url: Il file del rapporto.
    /// - Returns: Il rapporto.
    /// - Throws: ``AppError`` se il file manca o non è valido.
    private static func readReport(at url: URL) throws -> VMAFReport {
        guard let data = try? Data(contentsOf: url) else {
            throw AppError("FFmpeg non ha prodotto il rapporto dell'analisi.")
        }

        do {
            return try JSONDecoder().decode(VMAFReport.self, from: data)
        } catch {
            throw AppError("Rapporto VMAF non valido: \(error.localizedDescription)")
        }
    }

    // MARK: - Confronto visivo

    /// Estrae un fotogramma come immagine PNG.
    ///
    /// - Parameters:
    ///   - url: Il file video.
    ///   - index: Il numero del fotogramma, contato dall'inizio del video o dello spezzone, come in libvmaf.
    ///   - clip: Lo spezzone da cui contare; `nil` per il file intero.
    /// - Returns: I dati dell'immagine PNG.
    /// - Throws: ``AppError`` se FFmpeg non restituisce il fotogramma.
    static func extractFrame(from url: URL, index: Int, clip: ClipRange?) async throws -> Data {
        let result = try await FFmpegProcessRunner.run(
            executableURL: MediaToolPaths.ffmpeg,
            arguments: ["-hide_banner", "-loglevel", "error"]
                + (clip?.inputArguments ?? [])
                + [
                    "-i", url.path,
                    "-map", "0:v:0",
                    "-vf", "select=eq(n\\,\(index))",
                    "-frames:v", "1",
                    "-f", "image2pipe",
                    "-c:v", "png",
                    "-"
                ]
        )

        guard !result.standardOutput.isEmpty else {
            throw AppError("FFmpeg non ha restituito il fotogramma \(index).")
        }

        return result.standardOutput
    }
}
