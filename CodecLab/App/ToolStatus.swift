// ToolStatus.swift
// Lo stato degli strumenti esterni: FFmpeg, FFprobe, encoder hardware, libvmaf, AAC di Apple.

import Foundation
import Observation

/// Che cosa c'è sul Mac: le versioni di FFmpeg e FFprobe e i componenti che servono a CodecLab.
///
/// Si aggiorna con ``check(using:)`` all'apertura della finestra; la sezione Sistema lo mostra
/// e le altre sezioni lo consultano per attivare o disattivare i pulsanti.
@MainActor
@Observable
final class ToolStatus {
    /// La versione di FFmpeg; `nil` se non è stato trovato.
    private(set) var ffmpegVersion: String?
    /// La versione di FFprobe; `nil` se non è stato trovato.
    private(set) var ffprobeVersion: String?
    /// Vero se VideoToolbox codifica in H.264; `nil` prima della verifica.
    private(set) var isH264HardwareEncoderAvailable: Bool?
    /// Vero se VideoToolbox codifica in HEVC; `nil` prima della verifica.
    private(set) var isHEVCHardwareEncoderAvailable: Bool?
    /// Vero se FFmpeg include libvmaf; `nil` prima della verifica.
    private(set) var isLibVMAFAvailable: Bool?
    /// Vero se FFmpeg include l'encoder AAC di AudioToolbox; `nil` prima della verifica.
    private(set) var isAppleAACAvailable: Bool?
    /// Le informazioni sotto le voci di Sistema ("h264", "hevc", "libvmaf", "aac_at"): encoder secondo FFmpeg,
    /// versione di libvmaf e modelli usati.
    private(set) var details: [String: String] = [:]
    /// Vero durante la verifica degli strumenti.
    private(set) var isChecking = false
    /// Vero dopo la prima verifica degli strumenti, riuscita o no.
    private(set) var hasChecked = false

    /// Vero se FFmpeg e FFprobe sono stati trovati: senza, non si può importare né codificare.
    var areToolsAvailable: Bool {
        ffmpegVersion != nil && ffprobeVersion != nil
    }

    /// Verifica FFmpeg, FFprobe e i loro componenti.
    ///
    /// - Parameter services: I servizi che eseguono la verifica.
    /// - Throws: L'errore della verifica, se FFmpeg o FFprobe mancano; lo stato viene comunque aggiornato.
    func check(using services: any MediaServices) async throws {
        guard !isChecking else { return }

        isChecking = true
        defer {
            isChecking = false
            hasChecked = true
        }

        let status: MediaToolStatus

        do {
            status = try await services.checkTools()
        } catch {
            ffmpegVersion = nil
            ffprobeVersion = nil
            throw error
        }

        ffmpegVersion = status.ffmpegVersion
        ffprobeVersion = status.ffprobeVersion
        isH264HardwareEncoderAvailable = status.isH264HardwareEncoderAvailable
        isHEVCHardwareEncoderAvailable = status.isHEVCHardwareEncoderAvailable
        isLibVMAFAvailable = status.isLibVMAFAvailable
        isAppleAACAvailable = status.isAppleAACAvailable
        details = [
            "h264": status.h264EncoderDetail,
            "hevc": status.hevcEncoderDetail,
            "libvmaf": status.libVMAFDetail,
            "aac_at": status.appleAACDetail
        ].compactMapValues { $0 }
    }
}
