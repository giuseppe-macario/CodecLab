// LibraryStore.swift
// La Libreria dei file originali: l'elenco, il suo salvataggio e la posizione attuale di ogni file.

import Foundation
import Observation

/// I file originali della Libreria, salvati in `MediaLibrary.json`.
///
/// Si occupa di ciò che riguarda solo la Libreria: aggiungere un file (o riconoscerlo se c'è già),
/// aggiornare un elemento, ritrovare la posizione attuale di un file tramite il suo bookmark.
/// Gli errori vengono lanciati: è ``AppViewModel`` a mostrarli.
@MainActor
@Observable
final class LibraryStore {
    /// I file della Libreria, dal più recente.
    private(set) var items: [MediaLibraryItem] = []

    /// Il file della Libreria; lo usa anche ``ExperimentRecords`` per salvarlo insieme agli esperimenti.
    let store: JSONStore<MediaLibraryItem>

    /// Crea la Libreria, vuota: il contenuto si legge con ``load()``.
    ///
    /// - Parameter directory: La cartella dei dati.
    init(directory: URL) {
        store = JSONStore(fileName: "MediaLibrary.json", directory: directory)
    }

    /// Legge la Libreria salvata.
    ///
    /// - Returns: Un avviso da mostrare, se qualcosa non è stato letto.
    func load() -> String? {
        do {
            let report = try store.loadReport()
            items = report.elements
            return report.warning
        } catch {
            return error.localizedDescription
        }
    }

    /// L'elemento con l'identificativo indicato.
    func item(_ id: UUID?) -> MediaLibraryItem? {
        guard let id else { return nil }
        return items.first { $0.id == id }
    }

    // MARK: Modifiche

    /// Salva un nuovo elenco e, se il salvataggio riesce, lo adotta.
    func save(_ updated: [MediaLibraryItem]) throws {
        try store.save(updated)
        items = updated
    }

    /// Adotta un elenco già salvato (da una transazione su più archivi).
    func adopt(_ saved: [MediaLibraryItem]) {
        items = saved
    }

    /// Modifica un elemento e salva. Se l'elemento non c'è più, non fa nulla.
    func update(_ id: UUID, _ change: (inout MediaLibraryItem) -> Void) throws {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }

        var updated = items
        change(&updated[index])
        try save(updated)
    }

    /// Aggiunge un file alla Libreria, se non c'è già.
    ///
    /// Se c'è già, completa i dati del video e la durata che all'importazione non erano stati letti
    /// (per esempio con un frame rate sconosciuto, o con una versione precedente dell'app).
    ///
    /// - Parameters:
    ///   - url: Il file.
    ///   - document: Le informazioni lette da FFprobe.
    /// - Returns: L'identificativo dell'elemento, nuovo o esistente.
    func add(_ url: URL, document: FFprobeDocument) throws -> UUID {
        let existing = items.first { item in
            var data = item.bookmarkData
            guard let resolved = try? Bookmark.resolve(&data, fileName: item.name) else { return false }
            return FileIdentity.isSameFile(resolved, url)
        }

        if let existing {
            let summary = existing.video ?? VideoSummary(document: document)
            let duration = existing.durationSeconds ?? document.format?.durationSeconds

            if summary != existing.video || duration != existing.durationSeconds {
                try update(existing.id) {
                    $0.video = summary
                    $0.durationSeconds = duration
                }
            }

            return existing.id
        }

        let item = try MediaLibraryItem(url: url, document: document)
        try save([item] + items)
        return item.id
    }

    // MARK: Posizione dei file

    /// La posizione attuale di un file della Libreria; salva il bookmark aggiornato, se macOS ne ha dato uno nuovo.
    ///
    /// - Throws: ``MediaLibraryError`` se l'elemento non c'è più o il file non è raggiungibile.
    func url(for id: UUID) throws -> URL {
        guard let item = item(id) else {
            throw MediaLibraryError.itemNotFound
        }

        var data = item.bookmarkData
        let url = try Bookmark.resolve(&data, fileName: item.name)

        if data != item.bookmarkData {
            // Un bookmark non aggiornato si risolve lo stesso: un errore di salvataggio non blocca il lavoro.
            try? update(id) { $0.bookmarkData = data }
        }

        return url
    }

    /// Le posizioni attuali di tutti i file della Libreria raggiungibili, senza montare dischi.
    func reachableURLs() -> [URL] {
        items.compactMap { item in
            var data = item.bookmarkData
            return try? Bookmark.resolve(&data, fileName: item.name, quietly: true)
        }
    }
}
