// JobFactory.swift
// Prepara i lavori che arrivano in testa alla coda: codifiche, analisi qualità, codifiche audio,
// analisi del video originale e preparazione delle serie. Ne salva anche i risultati.

import Foundation

/// La preparazione dei lavori della coda: è la funzione ``JobQueue/prepare`` della coda.
///
/// Ogni lavoro viene preparato quando arriva in testa alla coda, non quando viene accodato:
/// nel frattempo, con una coda lunga, un file potrebbe essere sparito o un esperimento eliminato.
/// Tutto il lavoro di FFmpeg che impegna il Mac passa da qui, uno alla volta, così i tempi
/// misurati restano confrontabili e ogni lavoro si può mettere in pausa o annullare.
@MainActor
final class JobFactory {
    /// La Libreria: i file originali.
    private let library: LibraryStore
    /// Esperimenti, analisi ed esperimenti audio, dove si salvano i risultati.
    private let records: ExperimentRecords
    /// Lo stato degli strumenti (per esempio se c'è libvmaf).
    private let tools: ToolStatus
    /// Le operazioni che eseguono FFmpeg e FFprobe.
    private let services: any MediaServices
    private unowned let queue: JobQueue
    /// Mostra un errore all'utente, con il contesto facoltativo («Analisi qualità non riuscita»).
    private let report: (Error, String?) -> Void

    /// Crea la preparazione dei lavori, con i componenti dell'app che le servono.
    ///
    /// - Parameters:
    ///   - library: La Libreria.
    ///   - records: Esperimenti, analisi ed esperimenti audio.
    ///   - tools: Lo stato degli strumenti.
    ///   - services: Le operazioni che eseguono FFmpeg e FFprobe.
    ///   - queue: La coda, per togliere lavori e accodare quelli delle serie.
    ///   - report: Come mostrare un errore all'utente.
    init(
        library: LibraryStore,
        records: ExperimentRecords,
        tools: ToolStatus,
        services: any MediaServices,
        queue: JobQueue,
        report: @escaping (Error, String?) -> Void
    ) {
        self.library = library
        self.records = records
        self.tools = tools
        self.services = services
        self.queue = queue
        self.report = report
    }

    /// Prepara il lavoro arrivato in testa alla coda.
    ///
    /// - Parameter next: Il lavoro.
    /// - Returns: Il lavoro pronto, o `nil` se non può partire (l'errore, se c'è, viene mostrato).
    func prepare(_ next: QueuedJob) -> PreparedJob? {
        switch next.kind {
        case .encoding:
            next.outputURL.flatMap { prepareEncoding(experimentID: next.subjectID, outputURL: $0) }
        case .qualityAnalysis:
            prepareQualityAnalysis(experimentID: next.subjectID)
        case .audioEncoding:
            next.outputURL.flatMap { prepareAudioEncoding(experimentID: next.subjectID, outputURL: $0) }
        case .sourceAnalysis:
            prepareSourceAnalysis(itemID: next.subjectID)
        case .seriesPreparation:
            next.series.flatMap { prepareSeries($0, seriesID: next.subjectID) }
        }
    }

    // MARK: - Codifica video

    /// Prepara la codifica di un esperimento video.
    ///
    /// A codifica riuscita l'esperimento viene aggiornato con il file prodotto e le sue analisi
    /// precedenti vengono eliminate (misuravano un altro file). Se la codifica viene annullata
    /// o fallisce, si tolgono dalla coda anche i lavori successivi dello stesso esperimento
    /// (nelle serie, la sua analisi), che non avrebbero nulla da analizzare.
    private func prepareEncoding(experimentID: UUID, outputURL: URL) -> PreparedJob? {
        guard let experiment = records.experiment(experimentID) else { return nil }

        guard experiment.settings.codec.profiles.contains(experiment.settings.profile) else {
            report(AppError("Profilo non compatibile con il codec."), nil)
            return nil
        }

        // La codifica sostituisce la destinazione: se poi il risultato non si potesse salvare,
        // l'esperimento descriverebbe un file che non esiste più. Meglio non partire.
        guard records.canRecordEncodings else {
            queue.removeAll(for: [experimentID])
            report(AppError("I dati degli esperimenti sono in sola lettura: la codifica non viene avviata per non sostituire un file senza poterne salvare il risultato."), "Codifica non avviata")
            return nil
        }

        // Ricontrollata qui: da quando è stata accodata, la destinazione potrebbe essere diventata di altri.
        if let conflict = records.destinationConflict(
            outputURL,
            forExperiment: experimentID,
            reserved: queue.pending.compactMap(\.outputURL)
        ) {
            queue.removeAll(for: [experimentID])
            report(AppError(conflict), "Codifica non avviata")
            return nil
        }

        let sourceURL: URL

        do {
            sourceURL = try records.sourceURL(ofExperiment: experimentID)
        } catch {
            report(error, nil)
            return nil
        }

        // Vero se la codifica sostituirà il file che l'esperimento ha già prodotto (una ricodifica sullo stesso
        // file): se il risultato nuovo non si registra, quello vecchio non descrive più il file.
        let replacesPreviousOutput = experiment.outputBookmarkData != nil
            && (try? records.outputURL(ofExperiment: experimentID)).map { FileIdentity.isSameFile($0, outputURL) } == true

        let job = ActiveJob(
            kind: .encoding,
            subjectID: experimentID,
            stage: "Codifica \(experiment.settings.codec.title) · \(experiment.settings.rateControlDescription)…",
            isProgressDeterminate: true,
            canPause: true
        )

        return PreparedJob(job: job, partialFileURL: EncodingService.partialURL(for: outputURL)) { [self] context in
            do {
                let output = try await services.encodeVideo(
                    settings: experiment.settings,
                    sourceURL: sourceURL,
                    outputURL: outputURL,
                    processControl: context.control,
                    elapsedDuration: context.elapsedDuration,
                    onProgress: context.onProgress
                )

                do {
                    try records.recordEncoding(output, for: experimentID)
                } catch {
                    // Il file è già nella destinazione: va trattato come un errore arrivato dopo lo spostamento.
                    throw OutputReplacedError(fileName: outputURL.lastPathComponent, underlying: error)
                }
            } catch is CancellationError {
                // Annullata: l'esperimento e un eventuale risultato precedente restano invariati
                // (la destinazione si sostituisce solo dopo l'ultima attesa, quando non si può più annullare).
                queue.removeAll(for: [experimentID])
            } catch let error as OutputReplacedError {
                // Il file nuovo c'è, ma l'esperimento non lo descrive. Se ha preso il posto del file
                // precedente, misure e analisi registrate non valgono più: si scartano.
                if replacesPreviousOutput {
                    try? records.discardOutput(ofExperiment: experimentID)
                }
                queue.removeAll(for: [experimentID])
                report(error, "Codifica non registrata")
            } catch {
                // Un tentativo fallito non cancella un risultato precedente valido.
                try? records.updateExperiment(experimentID) {
                    if $0.status != .completed {
                        $0.status = .failed
                    }
                }
                queue.removeAll(for: [experimentID])
                report(error, nil)
            }
        }
    }

    // MARK: - Analisi qualità

    /// Prepara l'analisi qualità di un esperimento codificato.
    private func prepareQualityAnalysis(experimentID: UUID) -> PreparedJob? {
        guard let experiment = records.experiment(experimentID) else { return nil }

        guard experiment.status == .completed else {
            report(AppError("È necessario completare prima la codifica."), nil)
            return nil
        }

        guard tools.isLibVMAFAvailable == true else {
            report(AppError("libvmaf non è disponibile o non ha i modelli VMAF v1: l'analisi qualità non è disponibile. Controlla la sezione Sistema."), nil)
            return nil
        }

        let sourceURL: URL
        let outputURL: URL

        do {
            sourceURL = try records.sourceURL(ofExperiment: experimentID)
            outputURL = try records.outputURL(ofExperiment: experimentID)
        } catch {
            report(error, nil)
            return nil
        }

        let job = ActiveJob(
            kind: .qualityAnalysis,
            subjectID: experimentID,
            stage: "Preparazione dell'analisi…",
            isProgressDeterminate: false,
            canPause: true
        )

        return PreparedJob(job: job) { [self] context in
            do {
                let output = try await services.analyzeQuality(
                    experiment: records.experiment(experimentID) ?? experiment,
                    sourceURL: sourceURL,
                    outputURL: outputURL,
                    processControl: context.control,
                    elapsedDuration: context.elapsedDuration,
                    onStage: { stage in context.job.stage = stage },
                    onVMAFStarted: { isDeterminate in
                        context.job.isProgressDeterminate = isDeterminate
                    },
                    onProgress: context.onProgress
                )

                // L'esperimento potrebbe essere stato eliminato durante l'analisi.
                guard records.experiment(experimentID) != nil else { return }
                try records.addAnalysis(output)
            } catch is CancellationError {
                // Annullata: non viene salvato alcun risultato parziale.
            } catch {
                report(error, "Analisi qualità non riuscita")
            }
        }
    }

    // MARK: - Codifica audio

    /// Prepara la codifica di un esperimento audio.
    private func prepareAudioEncoding(experimentID: UUID, outputURL: URL) -> PreparedJob? {
        guard let experiment = records.audioExperiment(experimentID) else { return nil }

        let sourceURL: URL

        do {
            sourceURL = try records.sourceURL(ofAudioExperiment: experimentID)
        } catch {
            report(error, nil)
            return nil
        }

        guard records.canRecordAudioEncodings else {
            report(AppError("I dati degli esperimenti audio sono in sola lettura: la codifica non viene avviata per non sostituire un file senza poterne salvare il risultato."), "Codifica non avviata")
            return nil
        }

        // Come per il video: vero se la codifica sostituirà il file già prodotto dall'esperimento.
        let replacesPreviousOutput = experiment.outputBookmarkData.flatMap { bookmark -> Bool? in
            var data = bookmark
            return (try? Bookmark.resolve(&data, fileName: "", quietly: true)).map { FileIdentity.isSameFile($0, outputURL) }
        } == true

        let job = ActiveJob(
            kind: .audioEncoding,
            subjectID: experimentID,
            stage: "Codifica audio (\(experiment.encoder.title), \(experiment.bitrateKbps) kb/s)…",
            isProgressDeterminate: true,
            canPause: true
        )

        return PreparedJob(job: job, partialFileURL: EncodingService.partialURL(for: outputURL)) { [self] context in
            do {
                let output = try await services.encodeAudio(
                    experiment,
                    sourceURL: sourceURL,
                    outputURL: outputURL,
                    processControl: context.control,
                    elapsedDuration: context.elapsedDuration,
                    onProgress: context.onProgress
                )

                do {
                    try records.updateAudioExperiment(experimentID) {
                        $0.status = .completed
                        $0.outputBookmarkData = output.bookmark
                        $0.output = output.info
                    }
                } catch {
                    throw OutputReplacedError(fileName: outputURL.lastPathComponent, underlying: error)
                }
            } catch is CancellationError {
                // Annullata: l'esperimento resta com'era.
            } catch let error as OutputReplacedError {
                if replacesPreviousOutput {
                    try? records.discardOutput(ofAudioExperiment: experimentID)
                }
                report(error, "Codifica non registrata")
            } catch {
                try? records.updateAudioExperiment(experimentID) {
                    if $0.status != .completed {
                        $0.status = .failed
                    }
                }
                report(error, nil)
            }
        }
    }

    // MARK: - Analisi del video originale

    /// Prepara l'analisi di un video originale: fotogrammi I/P/B e codifica di prova.
    ///
    /// Le due parti vengono eseguite una dopo l'altra; ogni risultato viene salvato nella Libreria
    /// appena è pronto. Se una parte non riesce, l'errore viene mostrato e le altre proseguono;
    /// se il lavoro viene annullato, le parti successive non partono.
    private func prepareSourceAnalysis(itemID: UUID) -> PreparedJob? {
        guard let item = library.item(itemID) else { return nil }

        let url: URL

        do {
            url = try library.url(for: itemID)
        } catch {
            report(error, "Analisi del video originale non avviata")
            return nil
        }

        let job = ActiveJob(
            kind: .sourceAnalysis,
            subjectID: itemID,
            stage: "Analisi di «\(item.name)»: fotogrammi I, P e B…",
            isProgressDeterminate: false,
            canPause: true
        )

        return PreparedJob(job: job) { [self] context in
            // I fotogrammi I, P e B.
            do {
                let frameTypes = try await services.frameTypes(url, processControl: context.control)
                let result = SourceAnalysisResult(
                    frameTypes: VideoFrameTypeSummary(frameTypes: frameTypes),
                    analyzedAt: Date(),
                    file: FileFingerprint(of: url)
                )
                try library.update(itemID) { $0.frameTypeScan = result }
            } catch is CancellationError {
                return
            } catch {
                report(error, "Scansione dei fotogrammi non riuscita")
            }

            guard !Task.isCancelled else { return }

            // La codifica di prova.
            context.job.stage = "Analisi di «\(item.name)»: codifica di prova…"

            do {
                var duration = library.item(itemID)?.durationSeconds

                if duration == nil {
                    duration = try await services.probe(url).format?.durationSeconds
                }

                guard let duration, duration > 0 else {
                    throw AppError("Impossibile leggere la durata del video originale.")
                }

                let reference = try await services.referenceBitrateKbps(
                    url,
                    start: 0,
                    duration: duration,
                    processControl: context.control
                )
                try saveComplexityMeasurement(referenceKbps: reference, duration: duration, sourceURL: url, itemID: itemID)
            } catch is CancellationError {
                return
            } catch {
                report(error, "Codifica di prova non riuscita")
            }
        }
    }

    /// Salva nella Libreria una codifica di prova fatta sull'intero video.
    private func saveComplexityMeasurement(referenceKbps: Double, duration: Double, sourceURL: URL, itemID: UUID) throws {
        let measurement = ComplexityMeasurement(
            referenceKbps: referenceKbps,
            isSampled: ComplexityProbe.samples(start: 0, duration: duration).count > 1,
            measuredAt: Date(),
            file: FileFingerprint(of: sourceURL)
        )

        try library.update(itemID) { $0.complexityMeasurement = measurement }
    }

    // MARK: - Serie di confronto

    /// Prepara una serie hardware / software: codifica di prova, scelta dei bitrate, creazione degli
    /// esperimenti e accodamento di codifiche e analisi, alternate così le curve si riempiono man mano.
    ///
    /// Gli esperimenti che esistono già con impostazioni equivalenti (vedi ``EncodingSettings/normalized``)
    /// non vengono duplicati; se esistono tutti, la serie non viene creata.
    ///
    /// - Parameters:
    ///   - request: File, impostazioni di partenza e cartella.
    ///   - seriesID: L'identificativo da dare alla serie.
    private func prepareSeries(_ request: SeriesRequest, seriesID: UUID) -> PreparedJob? {
        guard let source = library.item(request.sourceID) else { return nil }

        let job = ActiveJob(
            kind: .seriesPreparation,
            subjectID: seriesID,
            stage: "Serie su «\(source.name)»: codifica di prova per scegliere i bitrate…",
            isProgressDeterminate: false,
            canPause: true
        )

        return PreparedJob(job: job) { [self] context in
            do {
                try await createSeries(request, seriesID: seriesID, context: context)
            } catch is CancellationError {
                // Annullata: nessun esperimento creato.
            } catch {
                report(error, "Impossibile creare la serie")
            }
        }
    }

    /// Il lavoro della preparazione della serie (vedi ``prepareSeries(_:seriesID:)``).
    private func createSeries(_ request: SeriesRequest, seriesID: UUID, context: JobContext) async throws {
        let base = request.base
        let sourceURL = try library.url(for: request.sourceID)
        let document = try await services.probe(sourceURL)

        guard let video = document.videoStream else {
            throw AppError("Il file non contiene una traccia video.")
        }

        guard let source = library.item(request.sourceID) else {
            throw MediaLibraryError.itemNotFound
        }

        // La parte del video su cui lavora la serie: lo spezzone, se c'è, altrimenti tutto.
        guard let duration = base.clip?.durationSeconds ?? document.format?.durationSeconds, duration > 0 else {
            throw AppError("Impossibile leggere la durata del video originale.")
        }

        // Senza spezzone la prova riguarda l'intero file: se è già salvata nella Libreria
        // e il file non è cambiato, la si riusa (sullo stesso file dà sempre lo stesso risultato).
        let savedReference = base.clip == nil
            ? source.complexityMeasurement.flatMap { $0.file == FileFingerprint(of: sourceURL) ? $0.referenceKbps : nil }
            : nil

        let reference: Double

        if let savedReference {
            reference = savedReference
        } else {
            reference = try await services.referenceBitrateKbps(
                sourceURL,
                start: base.clip?.startSeconds ?? 0,
                duration: duration,
                processControl: context.control
            )

            if base.clip == nil {
                try? saveComplexityMeasurement(referenceKbps: reference, duration: duration, sourceURL: sourceURL, itemID: request.sourceID)
            }
        }

        try Task.checkCancellation()

        // Il bitrate dell'originale limita la scala solo se è compresso: un video non compresso
        // ha un bitrate enorme, che non dice nulla sulla qualità da recuperare.
        let sourceBitrate = source.video?.isUncompressed == true
            ? nil
            : (video.bitRateBitsPerSecond ?? document.format?.bitRateBitsPerSecond)

        let bitrates = ComparisonSeries.bitratesKbps(
            referenceKbps: reference,
            sourceBitrateKbps: sourceBitrate.map { Double($0) / 1000 }
        )

        // Solo le codifiche che non esistono già con impostazioni equivalenti.
        let missing = ComparisonSeries.settings(from: base, bitratesKbps: bitrates).filter { settings in
            !records.experiments.contains { $0.sourceVideoID == request.sourceID && $0.settings.isEquivalent(to: settings) }
        }

        // Il file potrebbe essere stato rimosso dalla Libreria durante la codifica di prova.
        guard library.item(request.sourceID) != nil else { return }

        guard !missing.isEmpty else {
            throw AppError("Esiste già una serie identica per questo file: stesse impostazioni e stessi bitrate.")
        }

        let series = missing.map { settings in
            var experiment = EncodingExperiment(source: source, settings: settings)
            experiment.seriesID = seriesID
            experiment.seriesReferenceKbps = reference
            return experiment
        }

        try records.commit(experiments: series + records.experiments)
        enqueue(series, sourceName: source.name, outputFolder: request.outputFolder)
    }

    /// Mette in coda codifica e analisi degli esperimenti di una serie, alternate.
    /// L'analisi solo se FFmpeg include libvmaf.
    private func enqueue(_ series: [EncodingExperiment], sourceName: String, outputFolder: URL) {
        let baseName = URL(fileURLWithPath: sourceName).deletingPathExtension().lastPathComponent
        var reserved = reservedOutputPaths()

        let queued = series.flatMap { experiment in
            let settings = experiment.settings
            // Per esempio akiyo_hevc_275k_hw.mp4; un numero in più se il nome è già preso.
            let outputURL = OutputNaming.availableFileURL(
                in: outputFolder,
                name: "\(baseName)_\(settings.codec.rawValue)_\(settings.videoBitrateKbps)k_\(settings.backend.fileNameTag)",
                extension: "mp4",
                reserved: reserved
            )
            reserved.insert(outputURL.standardizedFileURL.path)

            let encoding = QueuedJob(kind: .encoding, subjectID: experiment.id, outputURL: outputURL)

            return tools.isLibVMAFAvailable == true
                ? [encoding, QueuedJob(kind: .qualityAnalysis, subjectID: experiment.id)]
                : [encoding]
        }

        queue.enqueue(queued)
    }

    // MARK: - Nomi dei file

    /// I file che i lavori in coda devono ancora produrre: non vanno assegnati ad altre codifiche.
    func reservedOutputPaths() -> Set<String> {
        Set(queue.pending.compactMap { $0.outputURL?.standardizedFileURL.path })
    }
}

// MARK: - Nomi automatici

/// I nomi dei file prodotti dalle serie.
enum OutputNaming {
    /// Il primo nome libero per un file delle serie: `nome.estensione`, poi `nome_2.estensione`, `nome_3.estensione`…
    ///
    /// Un nome è occupato se il file esiste, se una codifica lo sta scrivendo (c'è il suo file parziale)
    /// o se un lavoro in coda lo produrrà. Così rifare una serie nella stessa cartella non sovrascrive
    /// i file della serie precedente. I file parziali rimasti da un'esecuzione interrotta vengono
    /// eliminati all'avvio (vedi ``PartialFileJournal``).
    ///
    /// - Parameters:
    ///   - folder: La cartella.
    ///   - name: Il nome senza estensione, per esempio `akiyo_hevc_275k_hw`.
    ///   - fileExtension: L'estensione, per esempio `mp4`.
    ///   - reserved: I percorsi già assegnati ad altri lavori.
    /// - Returns: Il file da produrre.
    static func availableFileURL(
        in folder: URL,
        name: String,
        extension fileExtension: String,
        reserved: Set<String>
    ) -> URL {
        let fileManager = FileManager.default

        var attempt = 1

        while true {
            let fileName = attempt == 1 ? "\(name).\(fileExtension)" : "\(name)_\(attempt).\(fileExtension)"
            let url = folder.appendingPathComponent(fileName)

            let isTaken = reserved.contains(url.standardizedFileURL.path)
                || fileManager.fileExists(atPath: url.path)
                || fileManager.fileExists(atPath: EncodingService.partialURL(for: url).path)

            if !isTaken { return url }
            attempt += 1
        }
    }
}
