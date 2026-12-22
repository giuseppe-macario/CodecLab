// ExperimentRecords.swift
// Esperimenti video, analisi qualità ed esperimenti audio: gli elenchi, il loro salvataggio
// (anche più elenchi insieme, o nessuno), i valori per fotogramma e la posizione dei file prodotti.

import Foundation
import Observation

/// Gli esperimenti e i loro risultati, salvati in `EncodingExperiments.json`, `QualityAnalysis.json`
/// e `AudioExperiments.json`, più i valori per fotogramma (``FrameDataStore``).
///
/// Le modifiche che toccano più elenchi (eliminare esperimenti con le loro analisi, sostituire
/// le analisi superate dopo una ricodifica) passano da ``commit(experiments:analyses:audio:libraryItems:)``,
/// che salva tutto o niente.
@MainActor
@Observable
final class ExperimentRecords {
    /// Gli esperimenti video, dal più recente.
    private(set) var experiments: [EncodingExperiment] = []
    /// Le analisi qualità, dalla più recente.
    private(set) var analyses: [VideoQualityAnalysisResult] = []
    /// Gli esperimenti audio, dal più recente.
    private(set) var audioExperiments: [AudioExperiment] = []

    /// Il file degli esperimenti video.
    let experimentStore: JSONStore<EncodingExperiment>
    /// Il file delle analisi.
    let analysisStore: JSONStore<VideoQualityAnalysisResult>
    /// Il file degli esperimenti audio.
    let audioStore: JSONStore<AudioExperiment>
    /// I valori di ogni fotogramma, in file a parte.
    let frameData: FrameDataStore
    /// La Libreria, da cui vengono i file originali degli esperimenti.
    private let library: LibraryStore

    /// Crea gli elenchi, vuoti: il contenuto si legge con ``load()``.
    ///
    /// - Parameters:
    ///   - directory: La cartella dei dati.
    ///   - library: La Libreria, che si salva insieme agli esperimenti quando un file viene rimosso.
    init(directory: URL, library: LibraryStore) {
        self.library = library
        experimentStore = JSONStore(fileName: "EncodingExperiments.json", directory: directory)
        analysisStore = JSONStore(fileName: "QualityAnalysis.json", directory: directory)
        audioStore = JSONStore(fileName: "AudioExperiments.json", directory: directory)
        frameData = FrameDataStore(directory: directory)
    }

    // MARK: Lettura e conversione

    /// Legge gli elenchi salvati e converte quelli delle versioni precedenti.
    ///
    /// Le versioni precedenti salvavano i valori di ogni fotogramma dentro gli elenchi: vengono spostati
    /// nei loro file e gli elenchi riscritti nel formato attuale, molto più piccolo.
    ///
    /// - Returns: Gli avvisi da mostrare, se qualcosa non è stato letto o convertito.
    func load() -> [String] {
        var warnings: [String] = []

        do {
            let report = try experimentStore.loadReport()
            experiments = report.elements
            warnings += [report.warning].compactMap { $0 }

            if report.schemaVersion < 2, let data = report.data {
                try convert(experimentStore) {
                    try keepLegacyCopy(data, of: experimentStore.fileName)
                    try migrateLegacyQuantization(from: data)
                    try experimentStore.save(experiments)
                }
            }
        } catch {
            warnings.append(error.localizedDescription)
        }

        do {
            let report = try analysisStore.loadReport()
            analyses = report.elements
            warnings += [report.warning].compactMap { $0 }

            if report.schemaVersion < 2, let data = report.data {
                try convert(analysisStore) {
                    try keepLegacyCopy(data, of: analysisStore.fileName)
                    try migrateLegacyAnalysisFrames(from: data)
                    try analysisStore.save(analyses)
                }
            }
        } catch {
            warnings.append(error.localizedDescription)
        }

        do {
            let report = try audioStore.loadReport()
            audioExperiments = report.elements
            warnings += [report.warning].compactMap { $0 }
        } catch {
            warnings.append(error.localizedDescription)
        }

        return warnings
    }

    /// Esegue la conversione di un file dal formato precedente. Se non riesce, il file non viene più
    /// salvato in questa sessione.
    ///
    /// Il formato attuale non contiene più i valori per fotogramma: se la conversione si interrompe
    /// prima di averli spostati nei loro file, un salvataggio successivo li cancellerebbe dal file.
    /// Lasciandolo com'è, la conversione si ripete al prossimo avvio.
    private func convert<Element>(_ store: JSONStore<Element>, _ body: () throws -> Void) throws {
        do {
            try body()
        } catch {
            store.preventSaving()
            throw AppError(
                """
                Impossibile convertire \(store.fileName) al formato attuale: \(error.localizedDescription)
                Le modifiche non verranno salvate fino al prossimo avvio, quando la conversione verrà ripetuta.
                """
            )
        }
    }

    /// I valori per fotogramma di un'analisi delle versioni precedenti.
    private struct LegacyAnalysisFrames: Decodable {
        let id: UUID
        let vmafPerFrame: [Double]?
        let frameSizes: [Int]?
        let frameTypes: String?
    }

    /// Il QP per fotogramma di un esperimento delle versioni precedenti.
    private struct LegacyExperimentQuantization: Decodable {
        struct Output: Decodable {
            let frameQuantizationSamples: [FrameQuantizationSample]?
        }

        let id: UUID
        let outputInfo: Output?
    }

    /// Un elemento che si legge se può: la conversione non deve fermarsi per un elemento rovinato.
    private struct Lenient<Value: Decodable>: Decodable {
        let value: Value?
        init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
    }

    /// Conserva, una volta sola, il file nel formato precedente prima di convertirlo
    /// (per esempio `QualityAnalysis.versione-1.json`): se la conversione si interrompe, nulla va perso.
    private func keepLegacyCopy(_ data: Data, of fileName: String) throws {
        let name = (fileName as NSString).deletingPathExtension + ".versione-1.json"
        let url = experimentStore.directory.appendingPathComponent(name)

        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        try data.write(to: url, options: .atomic)
    }

    /// Sposta nei loro file i valori per fotogramma delle analisi salvate dalle versioni precedenti.
    private func migrateLegacyAnalysisFrames(from data: Data) throws {
        let legacy = try JSONDecoder().decode([Lenient<LegacyAnalysisFrames>].self, from: data).compactMap(\.value)

        for entry in legacy where !frameData.hasAnalysisFrames(entry.id) {
            guard let vmaf = entry.vmafPerFrame, !vmaf.isEmpty else { continue }

            try frameData.saveAnalysisFrames(
                AnalysisFrameData(
                    vmafPerFrame: vmaf,
                    frameSizes: entry.frameSizes,
                    frameTypes: entry.frameTypes
                ),
                for: entry.id
            )
        }
    }

    /// Sposta nei loro file i QP per fotogramma degli esperimenti salvati dalle versioni precedenti.
    private func migrateLegacyQuantization(from data: Data) throws {
        let legacy = try JSONDecoder().decode([Lenient<LegacyExperimentQuantization>].self, from: data).compactMap(\.value)

        for entry in legacy {
            guard let samples = entry.outputInfo?.frameQuantizationSamples, !samples.isEmpty else { continue }
            try frameData.saveQuantization(samples, forExperiment: entry.id)
        }
    }

    // MARK: Ricerca

    /// L'esperimento video con l'identificativo indicato.
    func experiment(_ id: UUID) -> EncodingExperiment? {
        experiments.first { $0.id == id }
    }

    /// L'esperimento audio con l'identificativo indicato.
    func audioExperiment(_ id: UUID) -> AudioExperiment? {
        audioExperiments.first { $0.id == id }
    }

    /// L'analisi più recente di un esperimento.
    func latestAnalysis(for experimentID: UUID) -> VideoQualityAnalysisResult? {
        analyses
            .filter { $0.experimentID == experimentID }
            .max { $0.analyzedAt < $1.analyzedAt }
    }

    // MARK: Salvataggio

    /// Salva insieme gli elenchi indicati e, solo se tutti i salvataggi riescono, li adotta.
    ///
    /// Gli elenchi non indicati restano come sono. Se un salvataggio fallisce, quelli già fatti
    /// vengono annullati e l'errore viene rilanciato.
    ///
    /// - Parameters:
    ///   - newExperiments: Il nuovo elenco degli esperimenti video, se cambia.
    ///   - newAnalyses: Il nuovo elenco delle analisi, se cambia.
    ///   - newAudio: Il nuovo elenco degli esperimenti audio, se cambia.
    ///   - newLibrary: Il nuovo elenco della Libreria, se cambia anche quello.
    func commit(
        experiments newExperiments: [EncodingExperiment]? = nil,
        analyses newAnalyses: [VideoQualityAnalysisResult]? = nil,
        audio newAudio: [AudioExperiment]? = nil,
        libraryItems newLibrary: [MediaLibraryItem]? = nil
    ) throws {
        try PersistenceTransaction.perform { transaction in
            if let newExperiments {
                try transaction.save(newExperiments, in: experimentStore, previous: experiments)
            }
            if let newAnalyses {
                try transaction.save(newAnalyses, in: analysisStore, previous: analyses)
            }
            if let newAudio {
                try transaction.save(newAudio, in: audioStore, previous: audioExperiments)
            }
            if let newLibrary {
                try transaction.save(newLibrary, in: library.store, previous: library.items)
            }
        }

        // Analisi eliminate: anche i loro valori per fotogramma.
        if let newAnalyses {
            let kept = Set(newAnalyses.map(\.id))
            for removed in analyses where !kept.contains(removed.id) {
                frameData.removeAnalysisFrames(removed.id)
            }
        }

        // Esperimenti eliminati: anche il loro QP per fotogramma.
        if let newExperiments {
            let kept = Set(newExperiments.map(\.id))
            for removed in experiments where !kept.contains(removed.id) {
                frameData.removeQuantization(forExperiment: removed.id)
            }
        }

        if let newExperiments { experiments = newExperiments }
        if let newAnalyses { analyses = newAnalyses }
        if let newAudio { audioExperiments = newAudio }
        if let newLibrary { library.adopt(newLibrary) }
    }

    /// Modifica un esperimento video e salva. Se l'esperimento non c'è più, non fa nulla.
    func updateExperiment(_ id: UUID, _ change: (inout EncodingExperiment) -> Void) throws {
        guard let index = experiments.firstIndex(where: { $0.id == id }) else { return }

        var updated = experiments
        change(&updated[index])
        try commit(experiments: updated)
    }

    /// Modifica un esperimento audio e salva. Se l'esperimento non c'è più, non fa nulla.
    func updateAudioExperiment(_ id: UUID, _ change: (inout AudioExperiment) -> Void) throws {
        guard let index = audioExperiments.firstIndex(where: { $0.id == id }) else { return }

        var updated = audioExperiments
        change(&updated[index])
        try commit(audio: updated)
    }

    /// Aggiunge un'analisi appena conclusa, con i suoi valori per fotogramma.
    func addAnalysis(_ output: QualityAnalysisOutput) throws {
        try frameData.saveAnalysisFrames(output.frames, for: output.result.id)

        do {
            try commit(analyses: [output.result] + analyses)
        } catch {
            frameData.removeAnalysisFrames(output.result.id)
            throw error
        }
    }

    /// Registra una codifica riuscita: il file prodotto, le sue misure e il QP per fotogramma.
    ///
    /// Le analisi precedenti dell'esperimento vengono eliminate nella stessa transazione:
    /// misuravano un altro file, e mostrarle come attuali sarebbe sbagliato.
    ///
    /// - Returns: Il numero di analisi eliminate.
    @discardableResult
    func recordEncoding(_ output: EncodingServiceOutput, for experimentID: UUID) throws -> Int {
        guard let index = experiments.firstIndex(where: { $0.id == experimentID }) else { return 0 }

        var updatedExperiments = experiments
        updatedExperiments[index].status = .completed
        updatedExperiments[index].outputFileName = output.outputFileName
        updatedExperiments[index].outputBookmarkData = output.outputBookmarkData
        updatedExperiments[index].outputInfo = output.outputInfo

        let superseded = analyses.filter { $0.experimentID == experimentID }
        let updatedAnalyses = superseded.isEmpty ? nil : analyses.filter { $0.experimentID != experimentID }

        try commit(experiments: updatedExperiments, analyses: updatedAnalyses)

        // Il QP è facoltativo: se non si salva, il grafico del QP semplicemente non compare.
        // Il file della codifica precedente va comunque eliminato, perché descrive un altro file.
        do {
            try frameData.saveQuantization(output.frameQuantization, forExperiment: experimentID)
        } catch {
            frameData.removeQuantization(forExperiment: experimentID)
        }

        return superseded.count
    }

    /// Vero se i risultati di una codifica video si possono salvare: esperimenti e analisi
    /// non sono in sola lettura.
    ///
    /// Si controlla prima di avviare una codifica, perché la codifica sostituisce il file di destinazione:
    /// se poi il risultato non si potesse salvare, l'esperimento descriverebbe un file che non c'è più.
    var canRecordEncodings: Bool {
        !experimentStore.isReadOnly && !analysisStore.isReadOnly
    }

    /// Vero se i risultati di una codifica audio si possono salvare.
    var canRecordAudioEncodings: Bool {
        !audioStore.isReadOnly
    }

    /// Scarta ciò che l'esperimento registrava del suo file prodotto, quando quel file è stato sostituito
    /// da una nuova codifica il cui risultato non si è potuto registrare.
    ///
    /// L'esperimento torna «Errore», senza misure, analisi né QP: mostrarli descriverebbe un file diverso.
    /// Il bookmark resta: indica lo stesso percorso, ora occupato dal file nuovo, che così non viene
    /// assegnato come destinazione ad altri esperimenti.
    func discardOutput(ofExperiment id: UUID) throws {
        frameData.removeQuantization(forExperiment: id)

        guard let index = experiments.firstIndex(where: { $0.id == id }) else { return }

        var updated = experiments
        updated[index].status = .failed
        updated[index].outputInfo = nil

        let hasAnalyses = analyses.contains { $0.experimentID == id }
        try commit(experiments: updated, analyses: hasAnalyses ? analyses.filter { $0.experimentID != id } : nil)
    }

    /// Come ``discardOutput(ofExperiment:)``, per un esperimento audio.
    func discardOutput(ofAudioExperiment id: UUID) throws {
        try updateAudioExperiment(id) {
            $0.status = .failed
            $0.output = nil
        }
    }

    // MARK: Posizione dei file

    /// La posizione attuale del file originale di un esperimento video; salva il bookmark aggiornato.
    func sourceURL(ofExperiment id: UUID) throws -> URL {
        guard let experiment = experiment(id) else {
            throw AppError("Esperimento non trovato.")
        }

        var data = experiment.sourceBookmarkData
        let url = try Bookmark.resolve(&data, fileName: experiment.sourceName)

        if data != experiment.sourceBookmarkData {
            try? updateExperiment(id) { $0.sourceBookmarkData = data }
        }

        return url
    }

    /// La posizione attuale del video codificato di un esperimento; salva il bookmark aggiornato.
    func outputURL(ofExperiment id: UUID) throws -> URL {
        guard let experiment = experiment(id), var data = experiment.outputBookmarkData else {
            throw AppError("Questo esperimento non dispone ancora di un video codificato.")
        }

        let url = try Bookmark.resolve(&data, fileName: experiment.outputFileName ?? "codificato")

        if data != experiment.outputBookmarkData {
            try? updateExperiment(id) { $0.outputBookmarkData = data }
        }

        return url
    }

    /// La posizione attuale del file .m4a di un esperimento audio; salva il bookmark aggiornato.
    func outputURL(ofAudioExperiment id: UUID) throws -> URL {
        guard let experiment = audioExperiment(id), var data = experiment.outputBookmarkData else {
            throw AppError("Questo esperimento audio non dispone ancora di un file codificato.")
        }

        let url = try Bookmark.resolve(&data, fileName: experiment.output?.fileName ?? "codificato")

        if data != experiment.outputBookmarkData {
            try? updateAudioExperiment(id) { $0.outputBookmarkData = data }
        }

        return url
    }

    /// La posizione attuale del file originale di un esperimento audio; salva il bookmark aggiornato.
    func sourceURL(ofAudioExperiment id: UUID) throws -> URL {
        guard let experiment = audioExperiment(id) else {
            throw AppError("Esperimento audio non trovato.")
        }

        var data = experiment.sourceBookmarkData
        let url = try Bookmark.resolve(&data, fileName: experiment.sourceName)

        if data != experiment.sourceBookmarkData {
            try? updateAudioExperiment(id) { $0.sourceBookmarkData = data }
        }

        return url
    }

    /// Le posizioni attuali dei file prodotti dagli esperimenti (video e audio), tranne quelli
    /// degli esperimenti indicati, senza montare dischi.
    private func producedFileURLs(excluding excludedIDs: Set<UUID>) -> [URL] {
        let bookmarks = experiments.filter { !excludedIDs.contains($0.id) }.compactMap(\.outputBookmarkData)
            + audioExperiments.filter { !excludedIDs.contains($0.id) }.compactMap(\.outputBookmarkData)

        return bookmarks.compactMap { bookmark in
            var data = bookmark
            return try? Bookmark.resolve(&data, fileName: "", quietly: true)
        }
    }

    /// Perché un file non può essere la destinazione della codifica di un esperimento; `nil` se può.
    ///
    /// Una codifica sostituisce il file di destinazione se esiste già: non deve mai essere un file
    /// originale della Libreria, né il file prodotto da un altro esperimento, né un file che un'altra
    /// codifica in coda sta per produrre. Gli originali degli esperimenti sono sempre file della Libreria.
    ///
    /// - Parameters:
    ///   - url: La destinazione proposta.
    ///   - experimentID: L'esperimento da codificare: il suo file precedente si può sostituire.
    ///   - reserved: Le destinazioni dei lavori in coda e di quello in corso, di altri esperimenti.
    func destinationConflict(
        _ url: URL,
        forExperiment experimentID: UUID,
        reserved: [URL]
    ) -> String? {
        let name = "«\(url.lastPathComponent)»"

        func contains(_ urls: [URL]) -> Bool {
            urls.contains { FileIdentity.isSameFile($0, url) }
        }

        if contains(library.reachableURLs()) {
            return "\(name) è un file originale: la codifica lo sostituirebbe. Scegli un altro nome o un'altra cartella."
        }

        if contains(producedFileURLs(excluding: [experimentID])) {
            return "\(name) è il file di un altro esperimento: la codifica lo sostituirebbe. Scegli un altro nome."
        }

        if contains(reserved) {
            return "\(name) è già la destinazione di un'altra codifica in coda. Scegli un altro nome."
        }

        return nil
    }

    /// Vero se un file è usato da un elemento diverso da quelli indicati: un originale della Libreria
    /// o il file di un altro esperimento.
    ///
    /// Prima di spostare nel Cestino il file di un esperimento eliminato si controlla che nessun altro
    /// lo usi, per non togliere a un altro esperimento il suo file.
    func isFileInUse(_ url: URL, excluding excludedIDs: Set<UUID>) -> Bool {
        (library.reachableURLs() + producedFileURLs(excluding: excludedIDs)).contains { FileIdentity.isSameFile($0, url) }
    }
}
