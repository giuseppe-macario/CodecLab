// QualityAnalysis.swift
// Risultati dell'analisi VMAF/PSNR/SSIM: rapporto di libvmaf e risultato salvato.

import Foundation

// MARK: - Rapporto di libvmaf

/// Le medie delle tre metriche di qualità sull'intero video: VMAF, PSNR della luminanza e SSIM.
///
/// Sono i numeri principali di ogni analisi, quelli delle schede e delle curve.
struct QualityMetricSummary: Codable {
    /// Le statistiche di una metrica: CodecLab usa solo la media.
    struct Statistics: Codable {
        /// La media su tutti i fotogrammi.
        let mean: Double?
    }

    /// VMAF (0–100).
    let vmaf: Statistics?
    /// PSNR della luminanza, in dB.
    let psnrY: Statistics?
    /// SSIM (0–1), calcolato da libvmaf con la funzione "float_ssim".
    let ssim: Statistics?

    enum CodingKeys: String, CodingKey {
        case vmaf
        case psnrY = "psnr_y"
        case ssim = "float_ssim"
    }
}

/// Il rapporto prodotto da libvmaf durante l'analisi: le medie delle metriche e il VMAF di ogni fotogramma.
///
/// Il VMAF fotogramma per fotogramma serve a trovare i momenti peggiori, che la media nasconde,
/// e a disegnare il grafico del VMAF lungo il video.
struct VMAFReport: Decodable {
    /// Il numero di fotogrammi confrontati.
    let comparedFrameCount: Int
    /// Il VMAF di ogni fotogramma, in ordine, arrotondato a due decimali.
    let vmafPerFrame: [Double]
    /// Le medie delle metriche.
    let pooledMetrics: QualityMetricSummary

    /// Crea un rapporto a partire dai suoi valori.
    ///
    /// Serve per combinare due rapporti: quando il video viene ingrandito a 1080p,
    /// il VMAF viene da un calcolo e PSNR e SSIM da un altro.
    ///
    /// - Parameters:
    ///   - comparedFrameCount: Il numero di fotogrammi confrontati.
    ///   - vmafPerFrame: Il VMAF di ogni fotogramma.
    ///   - pooledMetrics: Le medie delle metriche.
    init(comparedFrameCount: Int, vmafPerFrame: [Double], pooledMetrics: QualityMetricSummary) {
        self.comparedFrameCount = comparedFrameCount
        self.vmafPerFrame = vmafPerFrame
        self.pooledMetrics = pooledMetrics
    }

    /// Una voce dell'elenco "frames": ogni fotogramma ha i propri valori, qui serve solo il VMAF.
    private struct FrameEntry: Decodable {
        struct Metrics: Decodable {
            let vmaf: Double?
        }

        let frameNum: Int
        let metrics: Metrics
    }

    enum CodingKeys: String, CodingKey {
        case frames
        case pooledMetrics = "pooled_metrics"
    }

    /// Legge il rapporto, ordina i fotogrammi e arrotonda il VMAF a due decimali,
    /// che bastano e riducono molto lo spazio occupato nei file salvati.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let frames = try container
            .decode([FrameEntry].self, forKey: .frames)
            .sorted { $0.frameNum < $1.frameNum }

        comparedFrameCount = frames.count
        vmafPerFrame = frames.compactMap { $0.metrics.vmaf.map { ($0 * 100).rounded() / 100 } }
        pooledMetrics = try container.decode(QualityMetricSummary.self, forKey: .pooledMetrics)
    }
}

// MARK: - Risultato dell'analisi

/// Il modello VMAF usato e l'eventuale cambio di risoluzione prima del calcolo.
///
/// Il modello predefinito (`vmaf_v0.6.1`) è tarato per un video visto su uno schermo 1080p: i video
/// che stanno dentro un riquadro 1920×1080 (1080×1920 se verticali) vengono ingranditi fino a riempirlo,
/// senza deformarli. I video 4K usano il modello per il 4K, alla loro risoluzione.
struct VMAFPlan: Equatable {
    /// Il modello predefinito di libvmaf.
    static let defaultModel = "vmaf_v0.6.1"
    /// Il modello di libvmaf per i video 4K.
    static let model4K = "vmaf_4k_v0.6.1"

    /// Il modello da usare.
    let model: String
    /// La larghezza a cui portare i due video prima del VMAF; `nil` per lasciarli come sono.
    let scaledWidth: Int?
    /// L'altezza a cui portare i due video prima del VMAF; `nil` per lasciarli come sono.
    let scaledHeight: Int?

    /// Il filtro `scale` di FFmpeg, bicubico come raccomandato per il VMAF; `nil` senza cambio di risoluzione.
    var scaleFilter: String? {
        guard let scaledWidth, let scaledHeight else { return nil }
        return "scale=\(scaledWidth):\(scaledHeight):flags=bicubic"
    }

    /// Vero se i video vengono ingranditi prima del VMAF.
    var isUpscaled: Bool { scaleFilter != nil }

    /// Sceglie modello e risoluzione per un video.
    ///
    /// - Parameters:
    ///   - width: La larghezza del video codificato.
    ///   - height: L'altezza del video codificato.
    static func forVideo(width: Int?, height: Int?) -> VMAFPlan {
        guard let width, let height, width > 0, height > 0 else {
            return VMAFPlan(model: defaultModel, scaledWidth: nil, scaledHeight: nil)
        }

        if min(width, height) >= 2160 {
            return VMAFPlan(model: model4K, scaledWidth: nil, scaledHeight: nil)
        }

        // Il riquadro di uno schermo 1080p, girato per i video verticali.
        let box = width >= height ? (width: 1920.0, height: 1080.0) : (width: 1080.0, height: 1920.0)
        let factor = min(box.width / Double(width), box.height / Double(height))

        guard factor > 1 else {
            return VMAFPlan(model: defaultModel, scaledWidth: nil, scaledHeight: nil)
        }

        // Dimensioni pari, come richiedono i formati 4:2:0, senza uscire dal riquadro.
        func even(_ value: Double) -> Int { max(2, Int(value.rounded(.down)) & ~1) }

        return VMAFPlan(
            model: defaultModel,
            scaledWidth: even(Double(width) * factor),
            scaledHeight: even(Double(height) * factor)
        )
    }
}

/// Il risultato di un'analisi della qualità: quanto il video codificato è fedele all'originale.
///
/// Contiene le medie di VMAF, PSNR e SSIM, le statistiche del VMAF per fotogramma (5° percentile,
/// minimo, fotogramma peggiore), il bitrate effettivo, la struttura dei fotogrammi e una copia
/// delle impostazioni di codifica, così il risultato resta leggibile anche se l'esperimento cambia.
///
/// I valori di ogni fotogramma (VMAF, dimensioni, tipi) non stanno qui ma in un file a parte
/// (``AnalysisFrameData``, salvato da ``FrameDataStore``), letto solo quando si apre il grafico
/// lungo il video: così l'elenco delle analisi resta piccolo anche con video lunghi.
struct VideoQualityAnalysisResult: Identifiable, Codable {
    /// L'identificativo dell'analisi.
    let id: UUID
    /// L'esperimento analizzato.
    let experimentID: UUID
    /// Il nome del file codificato al momento dell'analisi.
    let outputFileName: String
    /// La data dell'analisi.
    let analyzedAt: Date

    /// Il tempo impiegato per l'analisi, in secondi, escluse le pause.
    let analysisDurationSeconds: Double

    /// Il numero di fotogrammi dell'originale (o dello spezzone).
    let originalFrameCount: Int?
    /// Il numero di fotogrammi del video codificato.
    let outputFrameCount: Int?

    /// La dimensione del video codificato, in byte.
    let outputFileSizeBytes: Int64?
    /// Il bitrate effettivo della traccia video codificata, in bit al secondo: l'ascissa delle curve.
    let videoBitrateBitsPerSecond: Int64?

    /// Una copia delle impostazioni di codifica, conservata insieme al risultato.
    let encodingSettings: EncodingSettings

    /// Quanti fotogrammi I, P e B contiene il video codificato.
    let frameTypeSummary: VideoFrameTypeSummary?

    /// Il numero di fotogrammi confrontati.
    let comparedFrameCount: Int
    /// Le medie di VMAF, PSNR-Y e SSIM.
    let summary: QualityMetricSummary

    /// Il numero di valori di VMAF per fotogramma (salvati in ``AnalysisFrameData``).
    let vmafFrameCount: Int
    /// Il 5% dei fotogrammi ha un VMAF inferiore o uguale a questo valore.
    let vmafPercentile5: Double?
    /// Il VMAF del fotogramma peggiore.
    let vmafMinimum: Double?
    /// Il fotogramma con il VMAF più basso (contato dall'inizio del video o dello spezzone).
    let worstFrameIndex: Int?

    /// Vero se il VMAF è stato calcolato dopo aver ingrandito i video fino al formato 1080p, come
    /// raccomandato per il modello vmaf_v0.6.1 (PSNR e SSIM restano alla risoluzione originale).
    /// Nil nelle analisi fatte prima di questa modifica.
    let vmafAt1080p: Bool?
    /// Il modello VMAF usato; `nil` nelle analisi precedenti, che usavano sempre vmaf_v0.6.1.
    let vmafModel: String?

    /// Il frame rate del video codificato.
    let framesPerSecond: Double?

    /// Crea il risultato di un'analisi appena conclusa.
    ///
    /// - Parameters:
    ///   - experiment: L'esperimento analizzato.
    ///   - report: Il rapporto di libvmaf.
    ///   - plan: Il modello VMAF e l'eventuale ingrandimento usati.
    ///   - originalFrameCount: Il numero di fotogrammi dell'originale.
    ///   - outputFrameCount: Il numero di fotogrammi del video codificato.
    ///   - analysisDurationSeconds: Il tempo impiegato, in secondi.
    ///   - outputFileSizeBytes: La dimensione del video codificato, in byte.
    ///   - videoBitrateBitsPerSecond: Il bitrate effettivo della traccia video.
    ///   - frameTypeSummary: Quanti fotogrammi I, P e B contiene il video codificato.
    ///   - framesPerSecond: Il frame rate del video codificato.
    init(
        experiment: EncodingExperiment,
        report: VMAFReport,
        plan: VMAFPlan = VMAFPlan(model: VMAFPlan.defaultModel, scaledWidth: nil, scaledHeight: nil),
        originalFrameCount: Int? = nil,
        outputFrameCount: Int? = nil,
        analysisDurationSeconds: Double,
        outputFileSizeBytes: Int64? = nil,
        videoBitrateBitsPerSecond: Int64? = nil,
        frameTypeSummary: VideoFrameTypeSummary? = nil,
        framesPerSecond: Double? = nil
    ) {
        id = UUID()
        experimentID = experiment.id
        outputFileName = experiment.outputFileName ?? "Risultato"
        analyzedAt = Date()

        self.analysisDurationSeconds = analysisDurationSeconds
        self.originalFrameCount = originalFrameCount
        self.outputFrameCount = outputFrameCount
        self.outputFileSizeBytes = outputFileSizeBytes
        self.videoBitrateBitsPerSecond = videoBitrateBitsPerSecond
        encodingSettings = experiment.settings
        self.frameTypeSummary = frameTypeSummary

        comparedFrameCount = report.comparedFrameCount
        summary = report.pooledMetrics

        let statistics = VMAFFrameStatistics(report.vmafPerFrame)
        vmafFrameCount = statistics.count
        vmafPercentile5 = statistics.percentile5
        vmafMinimum = statistics.minimum
        worstFrameIndex = statistics.worstFrameIndex

        vmafAt1080p = plan.isUpscaled
        vmafModel = plan.model
        self.framesPerSecond = framesPerSecond
    }

    // MARK: Lettura, anche dei file salvati dalle versioni precedenti

    enum CodingKeys: String, CodingKey {
        case id, experimentID, outputFileName, analyzedAt, analysisDurationSeconds
        case originalFrameCount, outputFrameCount, outputFileSizeBytes, videoBitrateBitsPerSecond
        case encodingSettings, frameTypeSummary, comparedFrameCount, summary
        case vmafFrameCount, vmafPercentile5, vmafMinimum, worstFrameIndex
        case vmafAt1080p, vmafModel, framesPerSecond
    }

    /// Le chiavi delle versioni precedenti, che salvavano qui anche i valori di ogni fotogramma.
    private enum LegacyKeys: String, CodingKey {
        case vmafPerFrame
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        id = try container.decode(UUID.self, forKey: .id)
        experimentID = try container.decode(UUID.self, forKey: .experimentID)
        outputFileName = try container.decode(String.self, forKey: .outputFileName)
        analyzedAt = try container.decode(Date.self, forKey: .analyzedAt)
        analysisDurationSeconds = try container.decode(Double.self, forKey: .analysisDurationSeconds)
        originalFrameCount = try container.decodeIfPresent(Int.self, forKey: .originalFrameCount)
        outputFrameCount = try container.decodeIfPresent(Int.self, forKey: .outputFrameCount)
        outputFileSizeBytes = try container.decodeIfPresent(Int64.self, forKey: .outputFileSizeBytes)
        videoBitrateBitsPerSecond = try container.decodeIfPresent(Int64.self, forKey: .videoBitrateBitsPerSecond)
        encodingSettings = try container.decode(EncodingSettings.self, forKey: .encodingSettings)
        frameTypeSummary = try container.decodeIfPresent(VideoFrameTypeSummary.self, forKey: .frameTypeSummary)
        comparedFrameCount = try container.decode(Int.self, forKey: .comparedFrameCount)
        summary = try container.decode(QualityMetricSummary.self, forKey: .summary)
        vmafAt1080p = try container.decodeIfPresent(Bool.self, forKey: .vmafAt1080p)
        vmafModel = try container.decodeIfPresent(String.self, forKey: .vmafModel)
        framesPerSecond = try container.decodeIfPresent(Double.self, forKey: .framesPerSecond)

        if container.contains(.vmafFrameCount) {
            vmafFrameCount = try container.decode(Int.self, forKey: .vmafFrameCount)
            vmafPercentile5 = try container.decodeIfPresent(Double.self, forKey: .vmafPercentile5)
            vmafMinimum = try container.decodeIfPresent(Double.self, forKey: .vmafMinimum)
            worstFrameIndex = try container.decodeIfPresent(Int.self, forKey: .worstFrameIndex)
        } else {
            // Formato precedente: le statistiche si ricavano dai valori per fotogramma, che poi
            // vengono spostati nel loro file (vedi ``ExperimentRecords``).
            let legacy = try decoder.container(keyedBy: LegacyKeys.self)
            let statistics = VMAFFrameStatistics(try legacy.decodeIfPresent([Double].self, forKey: .vmafPerFrame) ?? [])

            vmafFrameCount = statistics.count
            vmafPercentile5 = statistics.percentile5
            vmafMinimum = statistics.minimum
            worstFrameIndex = statistics.worstFrameIndex
        }
    }

    /// Il percentile con il metodo del "rango più vicino".
    ///
    /// Il 5° percentile è il valore sotto cui, o al quale, cade il 5% peggiore dei fotogrammi.
    ///
    /// - Parameters:
    ///   - percent: Il percentile (0–100).
    ///   - values: I valori, in qualsiasi ordine.
    /// - Returns: Il valore del percentile, o `nil` se non ci sono valori.
    nonisolated static func percentile(_ percent: Double, of values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }

        let sorted = values.sorted()
        let rank = Int((percent / 100 * Double(sorted.count)).rounded(.up))

        return sorted[min(max(rank - 1, 0), sorted.count - 1)]
    }
}

/// Le statistiche del VMAF per fotogramma salvate nel risultato: quanti valori, 5° percentile,
/// minimo e fotogramma peggiore.
struct VMAFFrameStatistics {
    /// Il numero di valori.
    let count: Int
    /// Il 5° percentile (vedi ``VideoQualityAnalysisResult/percentile(_:of:)``).
    let percentile5: Double?
    /// Il valore più basso.
    let minimum: Double?
    /// La posizione del valore più basso.
    let worstFrameIndex: Int?

    /// Calcola le statistiche.
    ///
    /// - Parameter vmafPerFrame: Il VMAF di ogni fotogramma, nell'ordine del video.
    init(_ vmafPerFrame: [Double]) {
        count = vmafPerFrame.count
        percentile5 = VideoQualityAnalysisResult.percentile(5, of: vmafPerFrame)
        minimum = vmafPerFrame.min()
        worstFrameIndex = vmafPerFrame.indices.min { vmafPerFrame[$0] < vmafPerFrame[$1] }
    }
}

// MARK: - Valori per fotogramma

/// I valori di ogni fotogramma di un'analisi, salvati in un file a parte (vedi ``FrameDataStore``).
///
/// Servono solo ai grafici lungo il video e al confronto dei fotogrammi: si leggono quando
/// la scheda dell'analisi li mostra, non all'avvio dell'app.
nonisolated struct AnalysisFrameData: Codable, Equatable, Sendable {
    /// Il VMAF di ogni fotogramma.
    var vmafPerFrame: [Double]
    /// La dimensione di ogni fotogramma del video codificato, in byte, nell'ordine di visualizzazione.
    var frameSizes: [Int]?
    /// Il tipo di ogni fotogramma ("IBBPBBP…"), nello stesso ordine di ``frameSizes``.
    var frameTypes: String?
}

// MARK: - Dimensioni dei fotogrammi

/// I calcoli sulle dimensioni dei fotogrammi del video codificato: il loro ordine di visualizzazione
/// e il bitrate di ogni secondo.
///
/// Servono al grafico «Dimensione dei fotogrammi / Bitrate al secondo», che mostra dove l'encoder
/// ha speso più bit.
enum FrameSizeStatistics {

    /// Il bitrate di ogni secondo di video.
    ///
    /// I fotogrammi vengono raggruppati per secondo in base al frame rate; l'ultimo gruppo
    /// può essere più corto di un secondo, e il suo bitrate tiene conto della durata effettiva.
    ///
    /// - Parameters:
    ///   - frameSizes: La dimensione di ogni fotogramma, in byte, nell'ordine di visualizzazione.
    ///   - framesPerSecond: Il frame rate.
    /// - Returns: Il bitrate di ogni secondo, in kb/s; vuoto se il frame rate non è valido.
    static func bitratePerSecondKbps(frameSizes: [Int], framesPerSecond: Double) -> [Double] {
        guard framesPerSecond.isFinite, framesPerSecond > 0 else { return [] }

        var bytes: [Int] = []
        var frameCounts: [Int] = []

        for (index, size) in frameSizes.enumerated() {
            // Con frame rate non interi (29,97) i secondi non hanno tutti lo stesso numero di fotogrammi.
            let second = Int(Double(index) / framesPerSecond)

            // Con meno di un fotogramma al secondo, alcuni secondi restano senza fotogrammi.
            while bytes.count <= second {
                bytes.append(0)
                frameCounts.append(0)
            }

            bytes[second] += size
            frameCounts[second] += 1
        }

        return zip(bytes, frameCounts).map { bytes, frames in
            // byte × 8 = bit; diviso per la durata del gruppo (fotogrammi ÷ frame rate) e per 1000.
            // Un secondo senza fotogrammi dura un secondo intero.
            Double(bytes * 8) / (frames > 0 ? Double(frames) / framesPerSecond : 1) / 1000
        }
    }
}

