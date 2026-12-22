// FrameDataStore.swift
// I valori di ogni fotogramma (VMAF, dimensioni, tipi, QP), salvati in un file per analisi
// o per codifica e letti solo quando un grafico li mostra.

import Foundation

/// I valori di ogni fotogramma, in file separati dagli elenchi principali.
///
/// Un video di dieci minuti ha decine di migliaia di fotogrammi: tenere i loro valori negli elenchi
/// delle analisi e degli esperimenti li renderebbe enormi, da leggere tutti all'avvio e da riscrivere
/// a ogni modifica. Qui invece ogni analisi e ogni codifica hanno il proprio file, nella cartella
/// `FrameData` dei dati di CodecLab:
///
/// - `analysis-<id>.json`: VMAF, dimensioni e tipi dei fotogrammi di un'analisi (``AnalysisFrameData``);
/// - `encoding-<id>.json`: il QP di ogni fotogramma della codifica software di un esperimento.
///
/// La lettura avviene fuori dal thread principale.
final class FrameDataStore {
    /// La cartella dei file.
    let directory: URL

    /// Crea l'archivio.
    ///
    /// - Parameter directory: La cartella dei dati di CodecLab; i file stanno nella sua sottocartella `FrameData`.
    init(directory: URL = StorageLocation.defaultDirectory) {
        self.directory = directory.appendingPathComponent("FrameData", isDirectory: true)
    }

    /// Il file dei valori per fotogramma di un'analisi.
    private func analysisURL(_ id: UUID) -> URL {
        directory.appendingPathComponent("analysis-\(id.uuidString).json")
    }

    /// Il file del QP per fotogramma della codifica di un esperimento.
    private func encodingURL(_ id: UUID) -> URL {
        directory.appendingPathComponent("encoding-\(id.uuidString).json")
    }

    // MARK: Scrittura

    /// Salva i valori per fotogramma di un'analisi.
    func saveAnalysisFrames(_ frames: AnalysisFrameData, for analysisID: UUID) throws {
        try write(frames, to: analysisURL(analysisID))
    }

    /// Salva il QP per fotogramma della codifica di un esperimento; un elenco vuoto elimina il file.
    func saveQuantization(_ samples: [FrameQuantizationSample], forExperiment experimentID: UUID) throws {
        guard !samples.isEmpty else {
            removeQuantization(forExperiment: experimentID)
            return
        }

        try write(samples, to: encodingURL(experimentID))
    }

    /// Elimina i valori per fotogramma di un'analisi. Un file già assente non è un errore.
    func removeAnalysisFrames(_ analysisID: UUID) {
        try? FileManager.default.removeItem(at: analysisURL(analysisID))
    }

    /// Elimina il QP per fotogramma della codifica di un esperimento. Un file già assente non è un errore.
    func removeQuantization(forExperiment experimentID: UUID) {
        try? FileManager.default.removeItem(at: encodingURL(experimentID))
    }

    /// Vero se l'analisi ha i valori per fotogramma salvati.
    func hasAnalysisFrames(_ analysisID: UUID) -> Bool {
        FileManager.default.fileExists(atPath: analysisURL(analysisID).path)
    }

    // MARK: Lettura

    /// I valori per fotogramma di un'analisi, letti fuori dal thread principale.
    ///
    /// - Returns: I valori, o `nil` se il file manca o non è leggibile.
    func analysisFrames(_ analysisID: UUID) async -> AnalysisFrameData? {
        let url = analysisURL(analysisID)

        return await Task.detached(priority: .userInitiated) { () -> AnalysisFrameData? in
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? JSONDecoder().decode(AnalysisFrameData.self, from: data)
        }.value
    }

    /// Il QP per fotogramma della codifica di un esperimento, letto fuori dal thread principale.
    ///
    /// - Returns: I campioni, o `nil` se la codifica non li ha (per esempio VideoToolbox).
    func quantization(forExperiment experimentID: UUID) async -> [FrameQuantizationSample]? {
        let url = encodingURL(experimentID)

        return await Task.detached(priority: .userInitiated) { () -> [FrameQuantizationSample]? in
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? JSONDecoder().decode([FrameQuantizationSample].self, from: data)
        }.value
    }

    // MARK: Supporto

    /// Scrive un valore in JSON, in modo atomico, creando la cartella se serve.
    private func write<Value: Encodable>(_ value: Value, to url: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
    }
}
