// AudioPreviewPlayer.swift
// Riproduzione dei file audio codificati e dei loro originali, per giudicare la qualità a orecchio.

import AVFoundation
import Observation

/// Riproduce i file .m4a degli esperimenti audio e i file originali, uno alla volta.
///
/// Le misure dicono quanto pesa una traccia; l'ascolto dice come suona. Avviare un file ferma quello
/// in corso, così si possono confrontare l'originale e i diversi bitrate passando dall'uno all'altro.
/// Dell'originale si ascolta solo lo spezzone codificato, se la serie ne usa uno. La riproduzione
/// si ferma da sola alla fine.
///
/// Usa AVPlayer, che legge anche la traccia audio dei file video. I formati che AVFoundation non sa
/// riprodurre (per esempio alcuni MKV) vengono segnalati con un errore.
@MainActor
@Observable
final class AudioPreviewPlayer {
    /// Che cosa si sta ascoltando.
    enum Track: Hashable {
        /// Il file codificato di un esperimento audio.
        case encoded(UUID)
        /// L'originale di un gruppo di esperimenti (stesso file e stesso spezzone).
        case original(String)
    }

    /// Il file in riproduzione; `nil` se non suona niente.
    private(set) var playing: Track?
    /// Il file che si sta aprendo; `nil` se non se ne sta aprendo nessuno.
    private(set) var loading: Track?

    /// Il lettore in uso; `nil` se non suona niente.
    @ObservationIgnored private var player: AVPlayer?
    /// L'osservatore della fine della riproduzione.
    @ObservationIgnored private var endObserver: NSObjectProtocol?

    /// Riproduce un file, fermando quello in corso.
    ///
    /// - Parameters:
    ///   - track: Che cosa si ascolta.
    ///   - url: Il file.
    ///   - clip: Lo spezzone da ascoltare; `nil` per il file intero.
    /// - Throws: Un errore se il file non si apre o non ha un audio che AVFoundation sa riprodurre.
    func play(_ track: Track, url: URL, clip: ClipRange? = nil) async throws {
        stop()
        loading = track

        let asset = AVURLAsset(url: url)
        let isPlayable: Bool
        let audioTracks: [AVAssetTrack]

        do {
            isPlayable = try await asset.load(.isPlayable)
            audioTracks = try await asset.loadTracks(withMediaType: .audio)
        } catch {
            if loading == track { loading = nil }
            throw error
        }

        // Nel frattempo è stato avviato o fermato un altro file.
        guard loading == track else { return }

        guard isPlayable, !audioTracks.isEmpty else {
            loading = nil
            throw AppError("Impossibile riprodurre l'audio di «\(url.lastPathComponent)»: macOS non sa leggere questo formato.")
        }

        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)

        if let clip {
            let start = CMTime(seconds: clip.startSeconds, preferredTimescale: 600)
            item.forwardPlaybackEndTime = CMTime(seconds: clip.startSeconds + clip.durationSeconds, preferredTimescale: 600)
            _ = await player.seek(to: start, toleranceBefore: .zero, toleranceAfter: .zero)

            guard loading == track else { return }
        }

        let itemID = ObjectIdentifier(item)
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.playerDidFinish(itemID) }
        }

        player.play()

        self.player = player
        playing = track
        loading = nil
    }

    /// Ferma la riproduzione, o l'apertura di un file, se c'è.
    func stop() {
        player?.pause()
        player = nil

        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        endObserver = nil

        playing = nil
        loading = nil
    }

    /// Alla fine di un file torna allo stato iniziale, ma solo se è ancora quello in uso.
    private func playerDidFinish(_ finished: ObjectIdentifier) {
        guard let item = player?.currentItem, ObjectIdentifier(item) == finished else { return }
        stop()
    }
}
