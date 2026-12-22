// AppViewModel.swift
// Lo stato condiviso dall'interfaccia e le operazioni che le viste possono chiedere.
// Il lavoro vero è diviso tra ToolStatus (strumenti), LibraryStore (Libreria),
// ExperimentRecords (esperimenti e risultati), JobQueue (coda) e JobFactory (preparazione dei lavori).

import AppKit
import Foundation
import Observation

/// Il punto d'incontro tra l'interfaccia e il resto dell'app.
///
/// Le viste leggono da qui ciò che mostrano e chiedono qui ciò che vogliono fare: aggiungere un file,
/// creare un esperimento o una serie, avviare una codifica o un'analisi, eliminare qualcosa.
/// ``AppViewModel`` controlla che l'operazione sia possibile, la affida al componente giusto
/// e mostra gli errori:
///
/// - ``ToolStatus``: FFmpeg, FFprobe e i loro componenti;
/// - ``LibraryStore``: i file originali;
/// - ``ExperimentRecords``: esperimenti, analisi ed esperimenti audio, con i loro salvataggi;
/// - ``JobQueue`` e ``JobFactory``: tutto il lavoro di FFmpeg, uno alla volta.
///
/// Le operazioni che eseguono FFmpeg arrivano da fuori (``MediaServices``), come la cartella dei dati:
/// così i test possono provare i flussi dell'app con un servizio finto, in una cartella temporanea.
@MainActor
@Observable
final class AppViewModel {
    // MARK: Componenti

    /// Lo stato degli strumenti: FFmpeg, FFprobe, encoder hardware, libvmaf.
    let tools = ToolStatus()
    /// La Libreria dei file originali.
    let library: LibraryStore
    /// Esperimenti, analisi ed esperimenti audio.
    let records: ExperimentRecords
    /// La coda dei lavori FFmpeg, con il lavoro in corso.
    let jobs = JobQueue()

    /// Le operazioni che eseguono FFmpeg e FFprobe.
    private let services: any MediaServices
    /// La preparazione dei lavori della coda; creata nell'inizializzatore, dopo gli altri componenti.
    @ObservationIgnored private var factory: JobFactory!

    // MARK: Dati salvati

    /// I file della Libreria, dal più recente.
    var libraryItems: [MediaLibraryItem] { library.items }
    /// Gli esperimenti video, dal più recente.
    var experiments: [EncodingExperiment] { records.experiments }
    /// Le analisi qualità, dalla più recente.
    var qualityAnalysisResults: [VideoQualityAnalysisResult] { records.analyses }
    /// Gli esperimenti audio, dal più recente.
    var audioExperiments: [AudioExperiment] { records.audioExperiments }

    // MARK: File selezionato nella Libreria

    /// L'elemento della Libreria selezionato.
    private(set) var inspectedItemID: UUID?
    /// La posizione attuale del file selezionato.
    private(set) var inspectedURL: URL?
    /// Le informazioni sul file selezionato, lette con FFprobe.
    private(set) var probeDocument: FFprobeDocument?
    /// Vero mentre si leggono le informazioni di un file.
    private(set) var isInspectingMedia = false
    /// L'impronta del file selezionato: le analisi salvate si mostrano solo se la descrivono ancora.
    private var inspectedFingerprint: FileFingerprint?

    /// La scansione dei fotogrammi I/P/B del file selezionato, se è ancora valida.
    var sourceAnalysisResult: SourceAnalysisResult? {
        library.item(inspectedItemID)?.frameTypeScan.flatMap { $0.file == inspectedFingerprint ? $0 : nil }
    }

    /// La codifica di prova del file selezionato, se è ancora valida.
    var complexityMeasurement: ComplexityMeasurement? {
        library.item(inspectedItemID)?.complexityMeasurement.flatMap { $0.file == inspectedFingerprint ? $0 : nil }
    }

    /// Vero se l'analisi del file selezionato è in corso o in coda.
    var isAnalyzingSource: Bool {
        inspectedItemID.map { jobs.hasPending(.sourceAnalysis, for: $0) } ?? false
    }

    /// L'analisi del file selezionato, se è il lavoro in corso.
    var sourceAnalysisJob: ActiveJob? {
        guard let job = jobs.current, job.kind == .sourceAnalysis, job.subjectID == inspectedItemID else { return nil }
        return job
    }

    /// Vero mentre una serie sceglie i bitrate con la codifica di prova.
    var isEstimatingComplexity: Bool {
        jobs.current?.kind == .seriesPreparation
    }

    // MARK: File originale scelto in Analisi qualità e Relazione

    /// Il file originale scelto per ultimo in Analisi qualità o in Relazione: le due sezioni
    /// lo condividono, così passando dall'una all'altra si resta sullo stesso file.
    var focusedSourceID: UUID?

    // MARK: Aggiunta di file

    /// Vero mentre è aperta la finestra per aggiungere un file alla Libreria: la aprono
    /// il pulsante della Libreria e il comando Archivio › Aggiungi file… (⌘O).
    var isFileImporterPresented = false

    /// Vero se si può aggiungere un file: servono FFmpeg e FFprobe, e non deve esserne in lettura un altro.
    var canAddFiles: Bool {
        tools.areToolsAvailable && !isInspectingMedia
    }

    // MARK: Ricerca

    /// La frase scritta nella ricerca: resta quando si passa a un'altra sezione e si torna.
    var searchText = ""
    /// Il filtro ricavato dalla frase; `nil` prima della prima ricerca o se la frase non è stata capita.
    var searchFilter: ExperimentSearchFilter?
    /// Vero se il filtro viene da una riformulazione di Apple Intelligence: allora sotto la ricerca
    /// si mostra il filtro scritto come frase.
    var searchWasRewritten = false

    // MARK: File mancanti e messaggi

    /// Gli esperimenti il cui file originale non è più raggiungibile
    /// (cancellato, o su un disco scollegato). Aggiornati da ``refreshFileAvailability()``.
    private(set) var experimentsMissingSource: Set<UUID> = []
    /// Gli esperimenti il cui file codificato non è più raggiungibile.
    private(set) var experimentsMissingOutput: Set<UUID> = []

    /// Il messaggio di errore mostrato nell'avviso: resta finché l'utente non lo chiude.
    var errorMessage: String?

    // MARK: - Avvio

    /// Carica i dati salvati e si prepara a gestire la coda dei lavori.
    ///
    /// Se un file di dati non è leggibile, o lo è solo in parte, il problema viene mostrato all'utente
    /// (vedi ``JSONStore/loadReport()``); i file delle versioni precedenti vengono convertiti.
    ///
    /// - Parameters:
    ///   - services: Le operazioni che eseguono FFmpeg e FFprobe; nei test, un servizio finto.
    ///   - storageDirectory: La cartella dei dati; nei test, una cartella temporanea.
    ///   - partialFileJournal: Il registro dei file parziali, per ripulire dopo un'interruzione; `nil` nei test.
    ///   - observesApplication: Vero per seguire la chiusura dell'app e il ritorno nell'app.
    init(
        services: any MediaServices = FFmpegServices(),
        storageDirectory: URL = StorageLocation.defaultDirectory,
        partialFileJournal: PartialFileJournal? = PartialFileJournal(),
        observesApplication: Bool = true
    ) {
        self.services = services
        let library = LibraryStore(directory: storageDirectory)
        self.library = library
        records = ExperimentRecords(directory: storageDirectory, library: library)

        let warnings = [library.load()].compactMap { $0 } + records.load()

        if !warnings.isEmpty {
            errorMessage = warnings.joined(separator: "\n\n")
        }

        // Un file parziale rimasto da un'esecuzione interrotta (crash, arresto forzato) viene eliminato.
        partialFileJournal?.removeLeftover()
        jobs.partialFileJournal = partialFileJournal

        factory = JobFactory(
            library: library,
            records: records,
            tools: tools,
            services: services,
            queue: jobs,
            report: { [weak self] error, context in self?.report(error, context: context) }
        )

        jobs.prepare = { [weak self] in self?.factory.prepare($0) }
        jobs.onJobFinished = { [weak self] in self?.jobFinished() }

        if observesApplication {
            // Alla chiusura dell'app FFmpeg non deve restare in esecuzione (o sospeso) da solo.
            _ = NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.jobs.stopBeforeTermination()
                }
            }

            // Tornando nell'app (per esempio dopo aver cancellato file nel Finder) si ricontrollano i file.
            _ = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshFileAvailability()
                }
            }
        }

        refreshFileAvailability()
    }

    /// Alla fine di ogni lavoro: i file possono essere cambiati.
    private func jobFinished() {
        refreshFileAvailability()

        if let inspectedURL {
            inspectedFingerprint = FileFingerprint(of: inspectedURL)
        }
    }

    // MARK: - Strumenti

    /// Verifica FFmpeg, FFprobe e i loro componenti e aggiorna lo stato degli strumenti.
    ///
    /// Se FFmpeg o FFprobe mancano, l'errore viene mostrato all'utente.
    func checkTools() async {
        do {
            try await tools.check(using: services)
        } catch {
            report(error)
        }
    }

    // MARK: - File selezionato

    /// Legge le informazioni di un file e lo seleziona, aggiungendolo alla Libreria se non c'è già.
    ///
    /// Le analisi salvate del file si mostrano solo se il file non è cambiato da allora.
    ///
    /// - Parameter url: Il file.
    /// - Returns: Vero se le informazioni sono state lette; in caso di errore, l'errore è già stato mostrato.
    @discardableResult
    func inspectMedia(at url: URL) async -> Bool {
        guard !isInspectingMedia else { return false }

        isInspectingMedia = true
        defer { isInspectingMedia = false }

        // Se FFprobe non legge il file, o lo legge ma non è un video o un audio, un messaggio comprensibile
        // al posto dell'errore tecnico di FFprobe.
        guard let document = try? await services.probe(url), document.isUsableMedia else {
            report(AppError("«\(url.lastPathComponent)» non è un file video o audio leggibile: non è stato aggiunto alla Libreria."))
            return false
        }

        probeDocument = document
        inspectedURL = url
        inspectedFingerprint = FileFingerprint(of: url)

        do {
            inspectedItemID = try library.add(url, document: document)
        } catch {
            inspectedItemID = nil
            report(error, context: "Impossibile aggiungere il file alla libreria")
        }

        return true
    }

    /// Mette in coda l'analisi del video originale selezionato: fotogrammi I/P/B e codifica di prova.
    ///
    /// L'analisi legge tutto il video ed esegue una codifica di prova: passa dalla coda, così non rallenta le codifiche
    /// (falsandone i tempi) e si può mettere in pausa o annullare.
    func analyzeSource() {
        guard let id = inspectedItemID, !jobs.hasPending(.sourceAnalysis, for: id) else { return }
        jobs.enqueue(QueuedJob(kind: .sourceAnalysis, subjectID: id))
    }

    /// L'analisi del bitrate (costante o variabile) delle tracce di un file, sui primi 60 secondi.
    ///
    /// È una lettura breve dei pacchetti, senza decodifica: non passa dalla coda.
    func bitrateAnalysis(of url: URL, streams: [FFprobeStream]) async throws -> [Int: StreamBitrateAnalysis] {
        try await services.analyzeBitrate(url, streams: streams)
    }

    // MARK: - Libreria

    /// Apre un elemento della Libreria e ne legge le informazioni.
    ///
    /// - Parameter item: L'elemento.
    /// - Returns: Vero se le informazioni sono state lette.
    /// - Throws: ``MediaLibraryError/fileNotReachable(name:)`` se il file non è più raggiungibile.
    func openLibraryItem(_ item: MediaLibraryItem) async throws -> Bool {
        let url = try library.url(for: item.id)
        return await inspectMedia(at: url)
    }

    /// Quanti esperimenti e analisi dipendono da un file della Libreria.
    ///
    /// Serve a chiedere conferma prima di rimuovere un file: rimuoverlo elimina anche questi dati,
    /// e il messaggio dice esattamente che cosa sparisce.
    struct LibraryItemDependents {
        /// Il numero di esperimenti video.
        var videoExperiments = 0
        /// Il numero di esperimenti audio.
        var audioExperiments = 0
        /// Il numero di analisi qualità.
        var analyses = 0

        /// Vero se dal file non dipende nulla e lo si può rimuovere senza chiedere conferma.
        var isEmpty: Bool { videoExperiments + audioExperiments == 0 }

        /// L'elenco per il messaggio di conferma, per esempio "15 esperimenti video, 10 esperimenti audio e 12 analisi".
        var description: String {
            let parts = [
                (videoExperiments, "esperimento video", "esperimenti video"),
                (audioExperiments, "esperimento audio", "esperimenti audio"),
                (analyses, "analisi", "analisi"),
            ]
            .filter { $0.0 > 0 }
            .map { "\($0.0) \($0.0 == 1 ? $0.1 : $0.2)" }

            guard let last = parts.last else { return "" }
            return parts.count > 1 ? parts.dropLast().joined(separator: ", ") + " e " + last : last
        }
    }

    /// Conta gli esperimenti e le analisi che dipendono da un file della Libreria.
    func dependents(ofLibraryItem id: UUID) -> LibraryItemDependents {
        let videoIDs = Set(experiments.filter { $0.sourceVideoID == id }.map(\.id))

        return LibraryItemDependents(
            videoExperiments: videoIDs.count,
            audioExperiments: audioExperiments.filter { $0.sourceVideoID == id }.count,
            analyses: qualityAnalysisResults.filter { videoIDs.contains($0.experimentID) }.count
        )
    }

    /// Rimuove un file dalla Libreria insieme ai suoi esperimenti video e audio e alle loro analisi.
    ///
    /// Libreria, esperimenti, analisi ed esperimenti audio vengono salvati insieme, o per niente.
    /// I file codificati vanno nel Cestino; il file originale non viene toccato. Se una codifica
    /// o un'analisi di un esperimento del file è in corso, la rimozione viene rifiutata con un messaggio;
    /// l'analisi del file stesso, se è in corso, viene annullata.
    ///
    /// - Parameter id: L'elemento della Libreria.
    func removeFromLibrary(id: UUID) {
        let videoIDs = Set(experiments.filter { $0.sourceVideoID == id }.map(\.id))
        let audioIDs = Set(audioExperiments.filter { $0.sourceVideoID == id }.map(\.id))
        let experimentIDs = videoIDs.union(audioIDs)

        if let current = jobs.current, experimentIDs.contains(current.subjectID) {
            report(AppError("Un lavoro su questo file è in corso: annullalo prima di rimuovere il file dalla Libreria."))
            return
        }

        let removed = experiments.filter { videoIDs.contains($0.id) }
        let removedAudio = audioExperiments.filter { audioIDs.contains($0.id) }

        do {
            try records.commit(
                experiments: experiments.filter { !videoIDs.contains($0.id) },
                analyses: qualityAnalysisResults.filter { !videoIDs.contains($0.experimentID) },
                audio: audioExperiments.filter { !audioIDs.contains($0.id) },
                libraryItems: libraryItems.filter { $0.id != id }
            )
        } catch {
            report(error, context: "Impossibile rimuovere il file dalla Libreria")
            return
        }

        // Nessun lavoro in sospeso su ciò che non c'è più; l'analisi del file, se è in corso, si ferma.
        jobs.removeAll(for: experimentIDs.union([id]))
        if jobs.current?.kind == .sourceAnalysis, jobs.current?.subjectID == id {
            jobs.cancel()
        }

        for experiment in removed {
            moveToTrash(experiment.outputBookmarkData, fileName: experiment.outputFileName, excluding: experimentIDs)
        }
        for experiment in removedAudio {
            moveToTrash(experiment.outputBookmarkData, fileName: experiment.output?.fileName, excluding: experimentIDs)
        }

        if inspectedItemID == id {
            inspectedItemID = nil
            inspectedURL = nil
            probeDocument = nil
            inspectedFingerprint = nil
        }

        refreshFileAvailability()
    }

    /// Rilegge con FFprobe le informazioni di un file della Libreria, per la relazione.
    ///
    /// - Returns: Le informazioni, o `nil` se il file non è raggiungibile o leggibile.
    ///   Nessun errore viene mostrato: la relazione si scrive comunque, con i dati salvati.
    func probeLibraryItem(_ id: UUID) async -> FFprobeDocument? {
        guard let url = try? library.url(for: id) else { return nil }
        return try? await services.probe(url)
    }

    /// L'impronta attuale di un file della Libreria, per sapere se le analisi salvate lo descrivono ancora.
    func fileFingerprint(of id: UUID) -> FileFingerprint? {
        guard let url = try? library.url(for: id) else { return nil }
        return FileFingerprint(of: url)
    }

    // MARK: - Disponibilità dei file

    /// Controlla quali esperimenti hanno perso il file originale o quello codificato.
    ///
    /// Si esegue all'avvio, al ritorno nell'app, aprendo Esperimenti video o Analisi e alla
    /// fine di ogni lavoro. I bookmark si risolvono senza montare dischi né mostrare finestre:
    /// un controllo di routine non deve bloccare l'app su un disco di rete.
    func refreshFileAvailability() {
        var missingSource = Set<UUID>()
        var missingOutput = Set<UUID>()

        // Qui i bookmark aggiornati non vengono salvati: lo fa chi apre davvero i file.
        for experiment in experiments {
            var source = experiment.sourceBookmarkData
            if (try? Bookmark.resolve(&source, fileName: experiment.sourceName, quietly: true)) == nil {
                missingSource.insert(experiment.id)
            }

            if var output = experiment.outputBookmarkData,
               (try? Bookmark.resolve(&output, fileName: experiment.outputFileName ?? "", quietly: true)) == nil {
                missingOutput.insert(experiment.id)
            }
        }

        // Assegnati solo se cambiano, per non ridisegnare le viste inutilmente.
        if missingSource != experimentsMissingSource { experimentsMissingSource = missingSource }
        if missingOutput != experimentsMissingOutput { experimentsMissingOutput = missingOutput }
    }

    /// La descrizione dei file mancanti di un esperimento, mostrata accanto ai pulsanti disattivati.
    func missingFilesDescription(for experimentID: UUID) -> String? {
        switch (experimentsMissingSource.contains(experimentID), experimentsMissingOutput.contains(experimentID)) {
        case (true, true): "Il file originale e quello codificato non sono più disponibili."
        case (true, false): "Il file originale non è più disponibile."
        case (false, true): "Il file codificato non è più disponibile."
        case (false, false): nil
        }
    }

    // MARK: - Esperimenti

    /// Crea un esperimento video, pronto per la codifica.
    ///
    /// Un esperimento equivalente a uno esistente (stesso file, stesse impostazioni che contano,
    /// vedi ``EncodingSettings/normalized``) darebbe lo stesso risultato e non viene creato.
    func createExperiment(sourceID: UUID, settings: EncodingSettings) {
        do {
            // Verifica che il file originale sia raggiungibile (e aggiorna il bookmark se serve).
            _ = try library.url(for: sourceID)

            guard let source = library.item(sourceID) else {
                throw MediaLibraryError.itemNotFound
            }

            let standard = settings.withStandardPasses.normalized

            guard !experiments.contains(where: { $0.sourceVideoID == sourceID && $0.settings.isEquivalent(to: standard) }) else {
                throw AppError("Esiste già un esperimento con queste impostazioni per questo file. Per rifarlo, usa ▶ sulla sua scheda.")
            }

            try records.commit(experiments: [EncodingExperiment(source: source, settings: standard)] + experiments)
        } catch {
            report(error)
        }
    }

    /// Mette in coda la codifica di un esperimento verso il file scelto.
    ///
    /// La destinazione non può essere un file originale, il file di un altro esperimento
    /// o la destinazione di un'altra codifica in coda: la codifica lo sostituirebbe.
    ///
    /// - Returns: Vero se la codifica è stata accodata; altrimenti il motivo viene mostrato.
    @discardableResult
    func enqueueEncoding(experimentID: UUID, outputURL: URL) -> Bool {
        guard records.experiment(experimentID) != nil, !jobs.hasPending(.encoding, for: experimentID) else { return false }

        let reserved = jobs.pending.filter { $0.subjectID != experimentID }.compactMap(\.outputURL)
            + [jobs.current?.subjectID == experimentID ? nil : jobs.currentOutputURL].compactMap { $0 }

        if let conflict = records.destinationConflict(outputURL, forExperiment: experimentID, reserved: reserved) {
            report(AppError(conflict), context: "Codifica non avviata")
            return false
        }

        jobs.enqueue(QueuedJob(kind: .encoding, subjectID: experimentID, outputURL: outputURL))
        return true
    }

    /// Mette in coda l'analisi qualità di un esperimento (anche dietro una sua codifica in coda).
    func enqueueQualityAnalysis(experimentID: UUID) {
        guard tools.isLibVMAFAvailable == true, records.experiment(experimentID) != nil,
              !jobs.hasPending(.qualityAnalysis, for: experimentID) else { return }

        jobs.enqueue(QueuedJob(kind: .qualityAnalysis, subjectID: experimentID))
    }

    /// Mette in coda la serie di confronto hardware / software per il codec scelto.
    ///
    /// Il lavoro della serie esegue la codifica di prova (``ComplexityProbe``) che misura la difficoltà
    /// del video, sceglie i quattro bitrate di ``ComparisonSeries``, crea gli esperimenti e accoda
    /// codifiche e analisi (vedi ``JobFactory``).
    ///
    /// - Parameters:
    ///   - sourceID: Il file originale, nella Libreria.
    ///   - base: Le impostazioni di partenza (encoder, GOP, audio, spezzone…).
    ///   - outputFolder: La cartella in cui salvare i video, con nomi automatici.
    func createComparisonSeries(sourceID: UUID, base: EncodingSettings, outputFolder: URL) {
        let request = SeriesRequest(sourceID: sourceID, base: base, outputFolder: outputFolder)

        // Un secondo clic sulla stessa serie non la accoda due volte.
        guard library.item(sourceID) != nil, !jobs.pending.contains(where: { $0.series == request }) else { return }

        jobs.enqueue(QueuedJob(kind: .seriesPreparation, subjectID: UUID(), series: request))
    }

    /// Gli esperimenti della stessa serie di quello indicato, compreso lui.
    func seriesMembers(of id: UUID) -> [EncodingExperiment] {
        guard let experiment = records.experiment(id) else { return [] }
        guard let seriesID = experiment.seriesID else { return [experiment] }
        return experiments.filter { $0.seriesID == seriesID }
    }

    /// Elimina degli esperimenti video, le loro analisi e i loro lavori in coda,
    /// e sposta nel Cestino i video codificati.
    ///
    /// Esperimenti e analisi vengono eliminati insieme, o per niente.
    ///
    /// - Returns: Vero se sono stati eliminati; falso se uno è in lavorazione o se il salvataggio
    ///   non è riuscito (in questo caso l'errore viene mostrato).
    @discardableResult
    func removeExperiments(ids: Set<UUID>) -> Bool {
        guard !ids.isEmpty, !ids.contains(where: { jobs.isRunning($0) }) else { return false }

        let removed = experiments.filter { ids.contains($0.id) }

        do {
            try records.commit(
                experiments: experiments.filter { !ids.contains($0.id) },
                analyses: qualityAnalysisResults.filter { !ids.contains($0.experimentID) }
            )
        } catch {
            report(error, context: "Impossibile eliminare l'esperimento")
            return false
        }

        jobs.removeAll(for: ids)

        for experiment in removed {
            moveToTrash(experiment.outputBookmarkData, fileName: experiment.outputFileName, excluding: ids)
        }

        refreshFileAvailability()
        return true
    }

    // MARK: - Analisi qualità

    /// L'analisi più recente di un esperimento.
    func latestQualityAnalysis(for experimentID: UUID) -> VideoQualityAnalysisResult? {
        records.latestAnalysis(for: experimentID)
    }

    /// Il frame rate del video codificato: quello letto durante l'analisi o, nelle analisi
    /// che non lo registravano, i fotogrammi confrontati divisi per la durata del video.
    func framesPerSecond(of result: VideoQualityAnalysisResult) -> Double? {
        if let framesPerSecond = result.framesPerSecond, framesPerSecond > 0 {
            return framesPerSecond
        }

        guard let duration = records.experiment(result.experimentID)?.outputInfo?.durationSeconds,
              duration > 0, result.vmafFrameCount > 0 else {
            return nil
        }

        // Presuppone un frame rate costante: serve solo a mostrare l'istante, non entra nei calcoli.
        return Double(result.vmafFrameCount) / duration
    }

    /// I valori di ogni fotogramma di un'analisi, letti dal loro file, e il QP per fotogramma.
    struct FrameDetails {
        /// VMAF, dimensioni e tipi dei fotogrammi; `nil` se il file manca.
        let frames: AnalysisFrameData?
        /// Il QP per fotogramma; vuoto per VideoToolbox.
        let quantization: [FrameQuantizationSample]
    }

    /// Legge i valori di ogni fotogramma di un'analisi e il QP della sua codifica, fuori dal thread principale.
    func frameDetails(for result: VideoQualityAnalysisResult) async -> FrameDetails {
        let frames = await records.frameData.analysisFrames(result.id)
        let quantization = await records.frameData.quantization(forExperiment: result.experimentID) ?? []

        return FrameDetails(frames: frames, quantization: quantization)
    }

    /// La posizione del file .m4a di un esperimento audio, per ascoltarlo.
    ///
    /// - Returns: Il file, o `nil` se non è raggiungibile (l'errore viene mostrato).
    func audioOutputURL(of experimentID: UUID) -> URL? {
        do {
            return try records.outputURL(ofAudioExperiment: experimentID)
        } catch {
            report(error, context: "Impossibile riprodurre il file audio")
            return nil
        }
    }

    /// La posizione del file originale di un esperimento audio, per ascoltarlo.
    ///
    /// - Returns: Il file, o `nil` se non è raggiungibile (l'errore viene mostrato).
    func audioSourceURL(of experimentID: UUID) -> URL? {
        do {
            return try records.sourceURL(ofAudioExperiment: experimentID)
        } catch {
            refreshFileAvailability()
            report(error, context: "Impossibile riprodurre il file originale")
            return nil
        }
    }

    /// Estrae lo stesso fotogramma dall'originale e dal video codificato, come immagini PNG.
    ///
    /// È una decodifica breve, chiesta dall'utente e attesa subito: non passa dalla coda.
    ///
    /// - Returns: Le due immagini, o `nil` se un file non è raggiungibile (l'errore viene mostrato).
    func frameImages(for result: VideoQualityAnalysisResult, index: Int) async -> (original: Data, encoded: Data)? {
        do {
            let sourceURL = try records.sourceURL(ofExperiment: result.experimentID)
            let outputURL = try records.outputURL(ofExperiment: result.experimentID)

            let original = try await services.extractFrame(from: sourceURL, index: index, clip: result.encodingSettings.clip)
            let encoded = try await services.extractFrame(from: outputURL, index: index, clip: nil)

            return (original, encoded)
        } catch {
            refreshFileAvailability()
            report(error, context: "Impossibile estrarre il fotogramma")
            return nil
        }
    }

    /// Elimina un'analisi, con i suoi valori per fotogramma.
    func removeQualityAnalysisResult(id: UUID) {
        do {
            try records.commit(analyses: qualityAnalysisResults.filter { $0.id != id })
        } catch {
            report(error, context: "Impossibile eliminare l'analisi")
        }
    }

    // MARK: - Audio

    /// Crea una serie audio e ne mette in coda le codifiche.
    ///
    /// La prima traccia audio del file, o dello spezzone, viene codificata con ogni encoder
    /// AAC disponibile ai bitrate di ``AudioExperiment/seriesBitratesKbps``. Le combinazioni
    /// che esistono già (stesso file, encoder, bitrate e spezzone) non vengono ripetute.
    ///
    /// - Parameters:
    ///   - sourceID: Il file originale, nella Libreria.
    ///   - clip: La parte del file da codificare; `nil` per il file intero.
    ///   - outputFolder: La cartella in cui salvare i file .m4a, con nomi automatici.
    func createAudioSeries(sourceID: UUID, clip: ClipRange?, outputFolder: URL) {
        do {
            _ = try library.url(for: sourceID)

            guard let source = library.item(sourceID) else {
                throw MediaLibraryError.itemNotFound
            }

            guard source.hasAudio else {
                throw AppError("Il file non contiene una traccia audio.")
            }

            // L'AAC di AudioToolbox si usa solo se FFmpeg lo include.
            let encoders = AudioEncoder.allCases.filter { $0 != .apple || tools.isAppleAACAvailable == true }

            let series = encoders.flatMap { encoder in
                AudioExperiment.seriesBitratesKbps.compactMap { bitrate -> AudioExperiment? in
                    let exists = audioExperiments.contains {
                        $0.sourceVideoID == sourceID && $0.encoder == encoder && $0.bitrateKbps == bitrate && $0.clip == clip
                    }
                    return exists ? nil : AudioExperiment(source: source, encoder: encoder, bitrateKbps: bitrate, clip: clip)
                }
            }

            guard !series.isEmpty else {
                throw AppError("Esiste già una serie audio identica per questo file: stessi encoder, bitrate e spezzone.")
            }

            try records.commit(audio: series + audioExperiments)

            let baseName = URL(fileURLWithPath: source.name).deletingPathExtension().lastPathComponent
            var reserved = factory.reservedOutputPaths()

            jobs.enqueue(series.map { experiment in
                // Per esempio akiyo_aac_at_96k.m4a; un numero in più se il nome è già preso.
                let outputURL = OutputNaming.availableFileURL(
                    in: outputFolder,
                    name: "\(baseName)_\(experiment.encoder.rawValue)_\(experiment.bitrateKbps)k",
                    extension: "m4a",
                    reserved: reserved
                )
                reserved.insert(outputURL.standardizedFileURL.path)

                return QueuedJob(kind: .audioEncoding, subjectID: experiment.id, outputURL: outputURL)
            })
        } catch {
            report(error, context: "Impossibile creare la serie audio")
        }
    }

    /// Elimina degli esperimenti audio e i loro lavori in coda, e sposta nel Cestino i file .m4a.
    ///
    /// - Returns: Vero se sono stati eliminati; falso se uno è in lavorazione o se il salvataggio
    ///   non è riuscito (in questo caso l'errore viene mostrato).
    @discardableResult
    func removeAudioExperiments(ids: Set<UUID>) -> Bool {
        guard !ids.isEmpty, !ids.contains(where: { jobs.isRunning($0) }) else { return false }

        let removed = audioExperiments.filter { ids.contains($0.id) }

        do {
            try records.commit(audio: audioExperiments.filter { !ids.contains($0.id) })
        } catch {
            report(error, context: "Impossibile eliminare l'esperimento audio")
            return false
        }

        jobs.removeAll(for: ids)

        for experiment in removed {
            moveToTrash(experiment.outputBookmarkData, fileName: experiment.output?.fileName, excluding: ids)
        }
        return true
    }

    // MARK: - Cestino

    /// Sposta nel Cestino un file prodotto da CodecLab. Un file già sparito non è un errore.
    ///
    /// Se il file è usato da un altro elemento (un originale della Libreria, il file di un altro
    /// esperimento), resta dov'è: eliminare un esperimento non deve togliere i file agli altri.
    ///
    /// - Parameters:
    ///   - bookmarkData: Il bookmark del file.
    ///   - fileName: Il nome del file, per i messaggi.
    ///   - excludedIDs: Gli esperimenti eliminati insieme a questo, che non contano come altri utenti del file.
    private func moveToTrash(_ bookmarkData: Data?, fileName: String?, excluding excludedIDs: Set<UUID>) {
        guard var data = bookmarkData,
              let url = try? Bookmark.resolve(&data, fileName: fileName ?? "codificato"),
              FileManager.default.fileExists(atPath: url.path),
              !records.isFileInUse(url, excluding: excludedIDs) else { return }

        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        } catch {
            report(error, context: "Impossibile spostare nel Cestino «\(url.lastPathComponent)»")
        }
    }

    // MARK: - Errori

    /// Chiude il messaggio di errore.
    func dismissError() {
        errorMessage = nil
    }

    /// Mostra un errore all'utente. Se c'è già un messaggio, il nuovo viene aggiunto in coda.
    ///
    /// - Parameters:
    ///   - error: L'errore.
    ///   - context: Che cosa non è riuscito, messo prima della descrizione dell'errore.
    func report(_ error: Error, context: String? = nil) {
        let message = context.map { "\($0): \(error.localizedDescription)" } ?? error.localizedDescription

        errorMessage = errorMessage.map { "\($0)\n\n\(message)" } ?? message
    }
}
