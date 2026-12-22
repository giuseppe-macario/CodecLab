// FlowTests.swift
// I flussi dell'app (AppViewModel, JobFactory, ExperimentRecords) e il salvataggio, con servizi finti.
//
// Strategia di verifica
// ---------------------
// Test di integrazione dei componenti dell'app con il file system reale, in cartelle temporanee,
// e un servizio finto al posto di FFmpeg e FFprobe (``MediaServices``): un «encoder» che scrive un file
// di pochi byte, un'«analisi» che restituisce valori fissi. Così si verificano i flussi completi
// (creare una serie, ricodificare, rimuovere un file) e le regole che proteggono i dati dell'utente,
// in pochi millisecondi e senza dipendere dagli strumenti installati.
//
// - Regole sui file: la destinazione di una codifica non può essere un originale o il file
//   di un altro esperimento; ricodificare elimina le analisi che misuravano il file precedente.
// - Coda: l'analisi dell'originale e la preparazione della serie sono lavori della coda.
// - Salvataggio: formato con versione, lettura tollerante, file delle versioni precedenti,
//   transazioni su più archivi, valori per fotogramma in file separati.

import Foundation
import Testing
@testable import CodecLab

// MARK: - Servizi finti

/// Al posto di FFmpeg: un «encoder» che scrive un file di pochi byte, un'«analisi» con valori fissi.
@MainActor
private final class FakeServices: MediaServices {
    let document: FFprobeDocument
    private(set) var frameTypeScans = 0

    init(document: FFprobeDocument) {
        self.document = document
    }

    func checkTools() async throws -> MediaToolStatus {
        MediaToolStatus(
            ffmpegVersion: "ffmpeg di prova",
            ffprobeVersion: "ffprobe di prova",
            isH264HardwareEncoderAvailable: true,
            isHEVCHardwareEncoderAvailable: true,
            isLibVMAFAvailable: true,
            isAppleAACAvailable: true
        )
    }

    func probe(_ url: URL) async throws -> FFprobeDocument { document }

    func analyzeBitrate(_ url: URL, streams: [FFprobeStream]) async throws -> [Int: StreamBitrateAnalysis] { [:] }

    func frameTypes(_ url: URL, processControl: FFmpegProcessControl) async throws -> [String] {
        frameTypeScans += 1
        return ["I", "B", "B", "P"]
    }

    func referenceBitrateKbps(_ url: URL, start: Double, duration: Double, processControl: FFmpegProcessControl) async throws -> Double {
        500
    }

    func encodeVideo(
        settings: EncodingSettings,
        sourceURL: URL,
        outputURL: URL,
        processControl: FFmpegProcessControl,
        elapsedDuration: () -> TimeInterval,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> EncodingServiceOutput {
        try Data("video \(settings.videoBitrateKbps)".utf8).write(to: outputURL)

        return EncodingServiceOutput(
            outputFileName: outputURL.lastPathComponent,
            outputBookmarkData: try Bookmark.create(for: outputURL),
            outputInfo: EncodingOutputInfo(
                fileSizeBytes: 10,
                durationSeconds: 10,
                encodingDurationSeconds: 1,
                videoBitrateBitsPerSecond: Int64(settings.videoBitrateKbps) * 1000
            ),
            frameQuantization: settings.backend == .software
                ? [FrameQuantizationSample(encodeOrder: 0, pictureOrderCount: 0, frameType: "I", qp: 22)]
                : []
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
        try Data("audio".utf8).write(to: outputURL)

        return (
            try Bookmark.create(for: outputURL),
            AudioOutputInfo(
                fileName: outputURL.lastPathComponent,
                fileSizeBytes: 5,
                bitrateBitsPerSecond: Int64(experiment.bitrateKbps) * 1000,
                durationSeconds: 10,
                encodingDurationSeconds: 0.1
            )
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
        let vmaf = [88.0, 91.5, 93.0]
        let report = VMAFReport(
            comparedFrameCount: vmaf.count,
            vmafPerFrame: vmaf,
            pooledMetrics: QualityMetricSummary(
                vmaf: .init(mean: 90.8),
                psnrY: .init(mean: 40),
                ssim: .init(mean: 0.98)
            )
        )

        return QualityAnalysisOutput(
            result: VideoQualityAnalysisResult(
                experiment: experiment,
                report: report,
                analysisDurationSeconds: 1,
                videoBitrateBitsPerSecond: experiment.outputInfo?.videoBitrateBitsPerSecond
            ),
            frames: AnalysisFrameData(vmafPerFrame: vmaf, frameSizes: [300, 100, 100], frameTypes: "IBB")
        )
    }

    func extractFrame(from url: URL, index: Int, clip: ClipRange?) async throws -> Data {
        Data()
    }
}

// MARK: - Ambiente di prova

/// Una cartella temporanea con un file «originale», i dati dell'app e un ``AppViewModel`` con servizi finti.
@MainActor
private struct Fixture {
    let directory: URL
    let sourceURL: URL
    let model: AppViewModel
    let services: FakeServices

    /// Il file originale, nella Libreria.
    var sourceID: UUID {
        get throws {
            guard let id = model.libraryItems.first?.id else { throw AppError("Il file originale non è nella Libreria.") }
            return id
        }
    }

    static let document = """
        {
          "streams": [
            { "index": 0, "codec_type": "video", "codec_name": "h264", "width": 352, "height": 288,
              "avg_frame_rate": "30/1", "r_frame_rate": "30/1", "pix_fmt": "yuv420p", "bit_rate": "5000000" },
            { "index": 1, "codec_type": "audio", "codec_name": "aac", "sample_rate": "48000", "channels": 2 }
          ],
          "format": { "format_name": "mov,mp4,m4a,3gp,3g2,mj2", "duration": "10", "size": "1000", "bit_rate": "5000000" }
        }
        """

    static func make() async throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("codeclab-flow-\(UUID())", isDirectory: true)
        let media = directory.appendingPathComponent("Video", isDirectory: true)
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)

        let sourceURL = media.appendingPathComponent("akiyo.mp4")
        try Data("originale".utf8).write(to: sourceURL)

        let services = FakeServices(document: try JSONDecoder().decode(FFprobeDocument.self, from: Data(document.utf8)))

        let model = AppViewModel(
            services: services,
            storageDirectory: directory.appendingPathComponent("Dati", isDirectory: true),
            partialFileJournal: nil,
            observesApplication: false
        )

        await model.checkTools()
        await model.inspectMedia(at: sourceURL)

        return Fixture(directory: directory, sourceURL: sourceURL, model: model, services: services)
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Una destinazione nella cartella dei video.
    func output(_ name: String) -> URL {
        sourceURL.deletingLastPathComponent().appendingPathComponent(name)
    }

    /// Crea un esperimento H.264 via software al bitrate indicato e ne restituisce l'identificativo.
    func createExperiment(kbps: Int, crf: Int = 23) throws -> UUID {
        var settings = EncodingSettings()
        settings.backend = .software
        settings.videoBitrateKbps = kbps
        settings.crfValue = crf

        model.createExperiment(sourceID: try sourceID, settings: settings)

        guard let id = model.experiments.first(where: { $0.settings.videoBitrateKbps == kbps })?.id else {
            throw AppError("Esperimento non creato.")
        }
        return id
    }

    /// Lascia lavorare la coda finché non ha finito (al massimo 5 secondi).
    func waitUntilIdle() async {
        var attempts = 0

        while model.jobs.isBusy, attempts < 500 {
            attempts += 1
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

// MARK: - Flussi dell'app

/// Test di integrazione dei flussi di ``AppViewModel`` con servizi finti.
@MainActor
struct AppFlowTests {

    @Test("La destinazione di una codifica non può essere il file originale")
    func destinationCannotBeTheSource() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.remove() }

        let id = try fixture.createExperiment(kbps: 500)

        #expect(!fixture.model.enqueueEncoding(experimentID: id, outputURL: fixture.sourceURL))
        #expect(fixture.model.errorMessage?.contains("file originale") == true)
        #expect(fixture.model.jobs.pending.isEmpty)

        // Anche scritto con maiuscole diverse (i dischi del Mac di solito non le distinguono).
        let shouted = fixture.sourceURL.deletingLastPathComponent().appendingPathComponent("AKIYO.MP4")
        #expect(!fixture.model.enqueueEncoding(experimentID: id, outputURL: shouted))

        #expect(try String(contentsOf: fixture.sourceURL, encoding: .utf8) == "originale")
    }

    @Test("La destinazione non può essere il file di un altro esperimento, né quella di un'altra codifica in coda")
    func destinationCannotBeAnotherExperimentsFile() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.remove() }

        let first = try fixture.createExperiment(kbps: 500)
        let second = try fixture.createExperiment(kbps: 1000)
        let shared = fixture.output("uscita.mp4")

        #expect(fixture.model.enqueueEncoding(experimentID: first, outputURL: shared))
        await fixture.waitUntilIdle()
        #expect(fixture.model.experiments.first { $0.id == first }?.status == .completed)

        fixture.model.dismissError()
        #expect(!fixture.model.enqueueEncoding(experimentID: second, outputURL: shared))
        #expect(fixture.model.errorMessage?.contains("un altro esperimento") == true)

        // Ricodificare lo stesso esperimento sullo stesso file, invece, è permesso.
        #expect(fixture.model.enqueueEncoding(experimentID: first, outputURL: shared))
        await fixture.waitUntilIdle()
    }

    @Test("Se gli esperimenti non si possono salvare, la codifica non parte e il file precedente resta intatto")
    func encodingDoesNotStartWhenResultsCannotBeSaved() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.remove() }

        let id = try fixture.createExperiment(kbps: 500)
        let output = fixture.output("uscita.mp4")

        fixture.model.enqueueEncoding(experimentID: id, outputURL: output)
        fixture.model.enqueueQualityAnalysis(experimentID: id)
        await fixture.waitUntilIdle()

        let analysis = try #require(fixture.model.latestQualityAnalysis(for: id))
        try Data("precedente".utf8).write(to: output)

        // Per esempio un file scritto da una versione più recente dell'app.
        fixture.model.records.experimentStore.preventSaving()
        fixture.model.dismissError()

        #expect(fixture.model.enqueueEncoding(experimentID: id, outputURL: output))
        await fixture.waitUntilIdle()

        #expect(try String(contentsOf: output, encoding: .utf8) == "precedente")
        #expect(fixture.model.errorMessage?.contains("sola lettura") == true)
        #expect(fixture.model.latestQualityAnalysis(for: id)?.id == analysis.id)
        #expect(fixture.model.experiments.first { $0.id == id }?.status == .completed)
    }

    @Test("Ricodificare un esperimento elimina le analisi che misuravano il file precedente")
    func reencodingRemovesSupersededAnalyses() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.remove() }

        let id = try fixture.createExperiment(kbps: 500)
        fixture.model.enqueueEncoding(experimentID: id, outputURL: fixture.output("prima.mp4"))
        fixture.model.enqueueQualityAnalysis(experimentID: id)
        await fixture.waitUntilIdle()

        let analysis = try #require(fixture.model.latestQualityAnalysis(for: id))
        #expect(analysis.vmafFrameCount == 3)
        #expect(analysis.worstFrameIndex == 0)
        #expect(await fixture.model.frameDetails(for: analysis).frames?.vmafPerFrame == [88, 91.5, 93])

        fixture.model.enqueueEncoding(experimentID: id, outputURL: fixture.output("dopo.mp4"))
        await fixture.waitUntilIdle()

        #expect(fixture.model.latestQualityAnalysis(for: id) == nil)
        #expect(fixture.model.qualityAnalysisResults.isEmpty)
        #expect(!fixture.model.records.frameData.hasAnalysisFrames(analysis.id))
        #expect(fixture.model.experiments.first { $0.id == id }?.outputFileName == "dopo.mp4")
    }

    @Test("Impostazioni diverse solo nei valori che non contano non creano un doppione")
    func equivalentSettingsAreDuplicates() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.remove() }

        _ = try fixture.createExperiment(kbps: 500, crf: 23)

        // A bitrate obiettivo il CRF non conta: è lo stesso esperimento.
        var settings = EncodingSettings()
        settings.backend = .software
        settings.videoBitrateKbps = 500
        settings.crfValue = 30
        fixture.model.createExperiment(sourceID: try fixture.sourceID, settings: settings)

        #expect(fixture.model.experiments.count == 1)
        #expect(fixture.model.errorMessage?.contains("Esiste già") == true)
    }

    @Test("L'analisi del video originale è un lavoro della coda e salva i due risultati")
    func sourceAnalysisRunsInTheQueue() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.remove() }

        fixture.model.analyzeSource()
        #expect(fixture.model.isAnalyzingSource)
        #expect(fixture.model.jobs.isBusy)

        // Un secondo clic non la accoda due volte.
        fixture.model.analyzeSource()
        #expect(fixture.model.jobs.pending.count + (fixture.model.jobs.current == nil ? 0 : 1) == 1)

        await fixture.waitUntilIdle()

        #expect(fixture.services.frameTypeScans == 1)
        #expect(fixture.model.sourceAnalysisResult?.frameTypes.totalFrames == 4)
        #expect(fixture.model.complexityMeasurement?.referenceKbps == 500)
        #expect(!fixture.model.isAnalyzingSource)
    }

    @Test("La serie si prepara in coda: otto esperimenti, codificati e analizzati; la stessa serie non si ripete")
    func seriesIsPreparedInTheQueue() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.remove() }

        let folder = fixture.sourceURL.deletingLastPathComponent()
        fixture.model.createComparisonSeries(sourceID: try fixture.sourceID, base: EncodingSettings(), outputFolder: folder)
        await fixture.waitUntilIdle()

        // La prova dà 500 kb/s: 250, 500, 1000 e 2000 kb/s, via hardware e via software.
        #expect(fixture.model.experiments.count == 8)
        #expect(Set(fixture.model.experiments.map(\.settings.videoBitrateKbps)) == [250, 500, 1000, 2000])
        #expect(fixture.model.experiments.allSatisfy { $0.status == .completed })
        #expect(fixture.model.qualityAnalysisResults.count == 8)
        #expect(Set(fixture.model.experiments.compactMap(\.seriesID)).count == 1)

        fixture.model.createComparisonSeries(sourceID: try fixture.sourceID, base: EncodingSettings(), outputFolder: folder)
        await fixture.waitUntilIdle()

        #expect(fixture.model.experiments.count == 8)
        #expect(fixture.model.errorMessage?.contains("serie identica") == true)
    }

    @Test("La serie audio non ripete le codifiche che esistono già")
    func audioSeriesWithoutDuplicates() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.remove() }

        let folder = fixture.sourceURL.deletingLastPathComponent()
        fixture.model.createAudioSeries(sourceID: try fixture.sourceID, clip: nil, outputFolder: folder)
        await fixture.waitUntilIdle()

        let count = AudioEncoder.allCases.count * AudioExperiment.seriesBitratesKbps.count
        #expect(fixture.model.audioExperiments.count == count)
        #expect(fixture.model.audioExperiments.allSatisfy { $0.status == .completed })

        fixture.model.createAudioSeries(sourceID: try fixture.sourceID, clip: nil, outputFolder: folder)
        #expect(fixture.model.audioExperiments.count == count)
        #expect(fixture.model.errorMessage?.contains("serie audio identica") == true)

        // Con uno spezzone è un'altra serie.
        fixture.model.dismissError()
        fixture.model.createAudioSeries(sourceID: try fixture.sourceID, clip: ClipRange(startSeconds: 0, durationSeconds: 5), outputFolder: folder)
        #expect(fixture.model.audioExperiments.count == count * 2)
        fixture.model.jobs.cancelAll()
        await fixture.waitUntilIdle()
    }

    @Test("Rimuovere un file dalla Libreria elimina insieme esperimenti, analisi ed esperimenti audio")
    func removingALibraryItemRemovesEverything() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.remove() }

        _ = try fixture.createExperiment(kbps: 500)
        _ = try fixture.createExperiment(kbps: 1000)
        let sourceID = try fixture.sourceID

        #expect(fixture.model.dependents(ofLibraryItem: sourceID).videoExperiments == 2)

        fixture.model.removeFromLibrary(id: sourceID)

        #expect(fixture.model.libraryItems.isEmpty)
        #expect(fixture.model.experiments.isEmpty)
        #expect(fixture.model.inspectedItemID == nil)

        // Rileggendo i dati da capo, è tutto coerente: niente esperimenti senza file.
        let reloaded = AppViewModel(
            services: FFmpegServices(),
            storageDirectory: fixture.directory.appendingPathComponent("Dati", isDirectory: true),
            partialFileJournal: nil,
            observesApplication: false
        )
        #expect(reloaded.libraryItems.isEmpty)
        #expect(reloaded.experiments.isEmpty)
        #expect(FileManager.default.fileExists(atPath: fixture.sourceURL.path))
    }
}

// MARK: - Controllo dei processi

/// Test unitari di ``FFmpegProcessControl``, senza avviare processi.
@MainActor
struct ProcessControlTests {

    @Test("Una pausa chiesta mentre un processo termina vale per il processo successivo")
    func pauseSurvivesBetweenProcesses() {
        let control = FFmpegProcessControl()
        let finished = Process()   // Mai avviato: come un processo appena terminato.

        control.install(finished)
        control.pause()
        control.clear(finished)

        #expect(control.isPauseRequested)

        control.resume()
        #expect(!control.isPauseRequested)
    }
}

// MARK: - Salvataggio

/// Test di integrazione del formato dei file di dati (``JSONStore``) e delle transazioni.
@MainActor
struct StorageFormatTests {
    private struct Item: Codable, Equatable {
        let name: String
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("codeclab-test-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("Il file contiene il numero di versione; i file della versione 1 (un elenco) si leggono ancora")
    func versionedEnvelope() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = JSONStore<Item>(fileName: "Elementi.json", directory: directory)
        try store.save([Item(name: "a")])

        let saved = try String(contentsOf: directory.appendingPathComponent("Elementi.json"), encoding: .utf8)
        #expect(saved.contains("\"schemaVersion\":2"))

        try Data(#"[{"name":"vecchio"}]"#.utf8).write(to: directory.appendingPathComponent("Vecchio.json"))
        let report = try JSONStore<Item>(fileName: "Vecchio.json", directory: directory).loadReport()

        #expect(report.elements == [Item(name: "vecchio")])
        #expect(report.schemaVersion == 1)
        #expect(report.warning == nil)
    }

    @Test("Un elemento illeggibile non fa perdere gli altri, e il file intero viene conservato")
    func partiallyUnreadableFile() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        try Data(#"{"schemaVersion":2,"items":[{"name":"a"},{"nome":"rovinato"},{"name":"b"}]}"#.utf8)
            .write(to: directory.appendingPathComponent("Elementi.json"))

        let report = try JSONStore<Item>(fileName: "Elementi.json", directory: directory).loadReport()

        #expect(report.elements == [Item(name: "a"), Item(name: "b")])
        #expect(report.warning?.contains("un elemento non è leggibile") == true)

        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(files.contains { $0.contains("illeggibile") })
    }

    @Test("Un file scritto da una versione più recente si legge ma non si sovrascrive")
    func newerVersionIsReadOnly() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let url = directory.appendingPathComponent("Elementi.json")
        try Data(#"{"schemaVersion":99,"items":[{"name":"futuro"}]}"#.utf8).write(to: url)

        let store = JSONStore<Item>(fileName: "Elementi.json", directory: directory)
        let report = try store.loadReport()

        #expect(report.elements == [Item(name: "futuro")])
        #expect(report.warning != nil)
        #expect(throws: AppError.self) { try store.save([]) }
        #expect(try String(contentsOf: url, encoding: .utf8).contains("99"))
    }

    @Test("Una transazione che fallisce a metà riporta indietro i salvataggi già fatti")
    func transactionRollsBack() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let first = JSONStore<Item>(fileName: "Primo.json", directory: directory)
        try first.save([Item(name: "prima")])

        // Il secondo archivio non si può scrivere: è di una versione più recente.
        try Data(#"{"schemaVersion":99,"items":[]}"#.utf8).write(to: directory.appendingPathComponent("Secondo.json"))
        let second = JSONStore<Item>(fileName: "Secondo.json", directory: directory)
        _ = try second.loadReport()

        #expect(throws: AppError.self) {
            try PersistenceTransaction.perform { transaction in
                try transaction.save([Item(name: "dopo")], in: first, previous: [Item(name: "prima")])
                try transaction.save([Item(name: "dopo")], in: second, previous: [])
            }
        }

        #expect(try first.load() == [Item(name: "prima")])
    }

    @Test("Le analisi delle versioni precedenti vengono convertite: valori per fotogramma in un file a parte")
    func legacyAnalysesAreMigrated() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        // Un'analisi nel formato attuale, trasformata in quella della versione 1:
        // un semplice elenco, con i valori di ogni fotogramma dentro l'analisi.
        let source = try MediaLibraryItem(url: directory, document: JSONDecoder().decode(FFprobeDocument.self, from: Data(Fixture.document.utf8)))
        let experiment = EncodingExperiment(source: source, settings: EncodingSettings())
        let analysis = VideoQualityAnalysisResult(
            experiment: experiment,
            report: VMAFReport(comparedFrameCount: 3, vmafPerFrame: [], pooledMetrics: QualityMetricSummary(vmaf: nil, psnrY: nil, ssim: nil)),
            analysisDurationSeconds: 1
        )

        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(analysis)) as? [String: Any])
        for key in ["vmafFrameCount", "vmafMinimum", "worstFrameIndex", "vmafModel"] {
            object[key] = nil
        }
        object["vmafPerFrame"] = [80.0, 95.0, 90.0]
        object["frameSizes"] = [100, 200, 300]
        object["frameTypes"] = "IPB"

        try JSONSerialization.data(withJSONObject: [object]).write(to: directory.appendingPathComponent("QualityAnalysis.json"))

        let records = ExperimentRecords(directory: directory, library: LibraryStore(directory: directory))
        #expect(records.load().isEmpty)

        let migrated = try #require(records.analyses.first)
        #expect(migrated.vmafFrameCount == 3)
        #expect(migrated.vmafMinimum == 80)
        #expect(migrated.worstFrameIndex == 0)

        let frames = await records.frameData.analysisFrames(migrated.id)
        #expect(frames?.vmafPerFrame == [80, 95, 90])
        #expect(frames?.frameSizes == [100, 200, 300])

        // Il file è ora nel formato attuale, e quello vecchio è conservato.
        let converted = try String(contentsOf: directory.appendingPathComponent("QualityAnalysis.json"), encoding: .utf8)
        #expect(converted.contains("schemaVersion"))
        #expect(!converted.contains("vmafPerFrame"))
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("QualityAnalysis.versione-1.json").path))
    }

    @Test("Una conversione non riuscita lascia il file nel formato precedente e non lo fa sovrascrivere")
    func failedMigrationKeepsTheLegacyFile() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try MediaLibraryItem(url: directory, document: JSONDecoder().decode(FFprobeDocument.self, from: Data(Fixture.document.utf8)))
        let experiment = EncodingExperiment(source: source, settings: EncodingSettings())
        let analysis = VideoQualityAnalysisResult(
            experiment: experiment,
            report: VMAFReport(comparedFrameCount: 3, vmafPerFrame: [], pooledMetrics: QualityMetricSummary(vmaf: nil, psnrY: nil, ssim: nil)),
            analysisDurationSeconds: 1
        )

        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(analysis)) as? [String: Any])
        object["vmafPerFrame"] = [80.0, 95.0, 90.0]

        let fileURL = directory.appendingPathComponent("QualityAnalysis.json")
        try JSONSerialization.data(withJSONObject: [object]).write(to: fileURL)

        // Al posto della cartella FrameData un file: i valori per fotogramma non si possono spostare.
        try Data().write(to: directory.appendingPathComponent("FrameData"))

        let records = ExperimentRecords(directory: directory, library: LibraryStore(directory: directory))
        let warnings = records.load()

        #expect(warnings.contains { $0.contains("convertire QualityAnalysis.json") })
        #expect(records.analyses.count == 1)

        // Un salvataggio successivo non deve cancellare i valori per fotogramma dal file.
        #expect(throws: (any Error).self) { try records.commit(analyses: []) }
        #expect(try String(contentsOf: fileURL, encoding: .utf8).contains("vmafPerFrame"))
    }
}
