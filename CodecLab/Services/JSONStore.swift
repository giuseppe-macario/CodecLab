// JSONStore.swift
// Salva e carica un elenco di elementi in un file JSON in ~/Library/Application Support/CodecLab
// (o in un'altra cartella, per i test), con il numero di versione del formato.
// In fondo, le transazioni che scrivono più archivi insieme, o nessuno.

import Foundation

/// Dove CodecLab conserva i propri dati.
enum StorageLocation {
    /// La cartella dei dati: ~/Library/Application Support/CodecLab.
    static var defaultDirectory: URL {
        URL.applicationSupportDirectory.appendingPathComponent("CodecLab", isDirectory: true)
    }
}

/// Un elenco di elementi salvato in un file JSON: è il modo in cui CodecLab conserva i dati tra un avvio e l'altro.
///
/// Libreria, esperimenti video e audio e analisi hanno ciascuno il proprio file, nella cartella
/// Application Support. Ogni salvataggio riscrive il file per intero, in modo atomico: se l'app si chiude
/// a metà, resta la versione precedente. I valori per fotogramma, che sono la parte pesante, stanno
/// in file a parte (vedi ``FrameDataStore``), così questi file restano piccoli.
///
/// Il file contiene il numero di versione del formato (``currentSchemaVersion``):
///
/// ```json
/// { "schemaVersion": 2, "items": [ … ] }
/// ```
///
/// I file delle versioni precedenti (un semplice elenco, versione 1) si leggono ancora.
///
/// La lettura è tollerante: se alcuni elementi non sono leggibili, gli altri vengono caricati
/// e una copia intatta del file viene messa da parte, così nulla va perso. Un file del tutto
/// illeggibile viene messo da parte e si riparte da un elenco vuoto. Un file scritto da una versione
/// più recente di CodecLab si legge, ma non viene sovrascritto.
final class JSONStore<Element: Codable> {
    /// La versione del formato scritta da questa versione dell'app.
    static var currentSchemaVersion: Int { 2 }

    /// Il risultato di una lettura.
    struct LoadReport {
        /// Gli elementi letti.
        var elements: [Element]
        /// La versione del formato del file letto (1 per i file senza numero di versione).
        var schemaVersion: Int
        /// Che cosa non è andato come previsto, da mostrare all'utente; `nil` se la lettura è completa.
        var warning: String?
        /// Il contenuto del file, per le conversioni dai formati precedenti; `nil` se il file non c'era.
        var data: Data?
    }

    /// Il nome del file, per esempio "EncodingExperiments.json".
    let fileName: String
    /// La cartella del file.
    let directory: URL

    /// Vero se il file non va sovrascritto: illeggibile e impossibile da mettere da parte,
    /// oppure scritto da una versione più recente dell'app.
    private(set) var isReadOnly = false

    /// Crea un archivio; il file viene letto solo da ``load()`` o ``loadReport()``.
    ///
    /// - Parameters:
    ///   - fileName: Il nome del file.
    ///   - directory: La cartella del file: ~/Library/Application Support/CodecLab, o un'altra per i test.
    init(
        fileName: String,
        directory: URL = StorageLocation.defaultDirectory
    ) {
        self.fileName = fileName
        self.directory = directory
    }

    /// Il percorso completo del file.
    private var fileURL: URL {
        directory.appendingPathComponent(fileName)
    }

    // MARK: Lettura

    /// Legge gli elementi salvati.
    ///
    /// - Returns: Gli elementi leggibili, o un elenco vuoto se il file non esiste.
    /// - Throws: ``AppError`` se il file non è leggibile affatto (in questo caso viene messo da parte).
    func load() throws -> [Element] {
        try loadReport().elements
    }

    /// Legge gli elementi salvati, con la versione del formato e gli eventuali problemi.
    ///
    /// - Returns: Gli elementi leggibili e che cosa non è andato come previsto.
    /// - Throws: ``AppError`` se il file non è leggibile affatto (in questo caso viene messo da parte).
    func loadReport() throws -> LoadReport {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return LoadReport(elements: [], schemaVersion: Self.currentSchemaVersion, warning: nil, data: nil)
        }

        let data: Data
        let decoded: (version: Int, items: [FailableItem<Element>])

        do {
            data = try Data(contentsOf: fileURL)
            decoded = try Self.decode(data)
        } catch {
            try setAside(after: error)
        }

        var warnings: [String] = []

        if decoded.version > Self.currentSchemaVersion {
            isReadOnly = true
            warnings.append("\(fileName) è stato scritto da una versione più recente di CodecLab: viene letto, ma le modifiche non verranno salvate per non danneggiarlo.")
        }

        let elements = decoded.items.compactMap(\.value)
        let unreadable = decoded.items.count - elements.count

        if unreadable > 0 {
            // Una copia intatta, perché il prossimo salvataggio conterrà solo gli elementi leggibili.
            let backupURL = backupURL()

            if (try? FileManager.default.copyItem(at: fileURL, to: backupURL)) != nil {
                let what = unreadable == 1
                    ? "un elemento non è leggibile ed è stato ignorato"
                    : "\(unreadable) elementi non sono leggibili e sono stati ignorati"
                warnings.append("In \(fileName) \(what); il file intero è conservato come \(backupURL.lastPathComponent).")
            } else {
                isReadOnly = true
                warnings.append("In \(fileName) alcuni elementi non sono leggibili e non è stato possibile metterne da parte una copia: le modifiche non verranno salvate.")
            }
        }

        return LoadReport(
            elements: elements,
            schemaVersion: decoded.version,
            warning: warnings.isEmpty ? nil : warnings.joined(separator: "\n"),
            data: data
        )
    }

    /// Legge il formato con il numero di versione o, se non c'è, il semplice elenco della versione 1.
    private static func decode(_ data: Data) throws -> (version: Int, items: [FailableItem<Element>]) {
        let decoder = JSONDecoder()

        if let envelope = try? decoder.decode(Envelope.self, from: data) {
            return (envelope.schemaVersion, envelope.items)
        }

        return (1, try decoder.decode([FailableItem<Element>].self, from: data))
    }

    /// Mette da parte un file illeggibile e lancia l'errore che lo dice.
    private func setAside(after error: Error) throws -> Never {
        let backupURL = backupURL()

        do {
            try FileManager.default.moveItem(at: fileURL, to: backupURL)
        } catch {
            // Non si è riusciti a metterlo da parte: da qui in poi non si salva, per non perderlo.
            isReadOnly = true
            throw AppError("Impossibile leggere \(fileName). Le modifiche non verranno salvate.")
        }

        throw AppError(
            """
            Impossibile leggere \(fileName): \(error.localizedDescription)
            Il file è stato conservato come \(backupURL.lastPathComponent).
            """
        )
    }

    /// Per esempio "MediaLibrary.illeggibile-1763478000.json": l'istante evita di sovrascrivere
    /// una copia messa da parte in precedenza.
    private func backupURL() -> URL {
        let base = fileURL.deletingPathExtension()
        var candidate = base.appendingPathExtension("illeggibile-\(Int(Date().timeIntervalSince1970)).json")
        var attempt = 2

        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = base.appendingPathExtension("illeggibile-\(Int(Date().timeIntervalSince1970))-\(attempt).json")
            attempt += 1
        }

        return candidate
    }

    // MARK: Scrittura

    /// Impedisce di sovrascrivere il file da qui in poi, per esempio quando la sua conversione
    /// da un formato precedente non è riuscita e un salvataggio ne perderebbe una parte.
    func preventSaving() {
        isReadOnly = true
    }

    /// Salva gli elementi, creando la cartella se serve.
    ///
    /// - Parameter elements: L'elenco completo da salvare.
    /// - Throws: Un errore se la scrittura non riesce, o ``AppError`` se il file non va sovrascritto.
    func save(_ elements: [Element]) throws {
        guard !isReadOnly else {
            throw AppError("\(fileName) non può essere aggiornato: le modifiche non vengono salvate per non danneggiarlo.")
        }

        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let data = try JSONEncoder().encode(Envelope(schemaVersion: Self.currentSchemaVersion, items: elements.map(FailableItem.init)))
        // Scrittura atomica: un'interruzione a metà non lascia un file troncato.
        try data.write(to: fileURL, options: .atomic)
    }

    // MARK: Formato

    /// Il file con il numero di versione.
    private struct Envelope: Codable {
        let schemaVersion: Int
        let items: [FailableItem<Element>]
    }
}

/// Un elemento che, se non è leggibile, diventa `nil` invece di far fallire la lettura dell'intero elenco.
private struct FailableItem<Value: Codable>: Codable {
    /// L'elemento, o `nil` se non era leggibile.
    let value: Value?

    /// Un elemento da salvare.
    init(_ value: Value) {
        self.value = value
    }

    init(from decoder: Decoder) throws {
        value = try? Value(from: decoder)
    }

    /// Scrive l'elemento così com'è, senza involucro.
    func encode(to encoder: Encoder) throws {
        try value.encode(to: encoder)
    }
}

// MARK: - Transazioni

/// Più salvataggi che riescono tutti o nessuno: se uno fallisce, quelli già fatti vengono annullati
/// riscrivendo il contenuto precedente.
///
/// Serve dove un'operazione tocca più file, per esempio l'eliminazione di un file della Libreria
/// con i suoi esperimenti video, le analisi e gli esperimenti audio: non devono restare dati a metà.
struct PersistenceTransaction {
    /// Come annullare i salvataggi già fatti, nell'ordine in cui sono stati fatti.
    private var rollbacks: [() -> Void] = []

    /// Esegue i salvataggi descritti da `body`; se uno fallisce, annulla quelli già fatti e rilancia l'errore.
    static func perform(_ body: (inout PersistenceTransaction) throws -> Void) throws {
        var transaction = PersistenceTransaction()

        do {
            try body(&transaction)
        } catch {
            for rollback in transaction.rollbacks.reversed() {
                rollback()
            }
            throw error
        }
    }

    /// Salva un elenco ricordando quello precedente, da riscrivere se la transazione fallisce.
    ///
    /// - Parameters:
    ///   - elements: Il nuovo contenuto.
    ///   - store: L'archivio.
    ///   - previous: Il contenuto attuale, da ripristinare in caso di errore.
    mutating func save<Element>(_ elements: [Element], in store: JSONStore<Element>, previous: [Element]) throws {
        try store.save(elements)
        rollbacks.append { try? store.save(previous) }
    }
}
