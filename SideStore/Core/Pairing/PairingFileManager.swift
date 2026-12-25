//
//  PairingFileManager.swift
//  SideStore
//
//  Created by Magesh K on 17/06/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import UniformTypeIdentifiers
import MinimuxerCommon

public struct PairingFileMetadata: Sendable {
    public let exists: Bool
    public let size: Int64
    public let creationDate: Date?
    public let modificationDate: Date?
}

final class PairingFileManager: NSObject {
    static let shared = PairingFileManager()

    static var supportedContentTypes: [UTType] {
        var types = AppConstants.Pairing.supportedExtensions.compactMap { UTType(filenameExtension: $0) }
        types.append(contentsOf: [.propertyList, .xml])
        return types
    }

    var activeProtocol: PairingProtocol {
        minimuxerPairingProtocol()
    }

    var persistedActiveProtocol: PairingProtocol? {
        get { UserDefaults.standard.activePairingProtocol }
        set { UserDefaults.standard.activePairingProtocol = newValue }
    }

    var preferredProtocol: PairingProtocol? {
        get { UserDefaults.standard.preferredPairingProtocol }
        set { UserDefaults.standard.preferredPairingProtocol = newValue }
    }

    nonisolated func defaultProtocol() -> PairingProtocol {
        if #available(iOS 17, tvOS 17, *) {
            return .rppairing
        } else {
            return .lockdown
        }
    }

    nonisolated func pairingFileURL(for mode: PairingProtocol) -> URL {
        let fileName = mode == .rppairing ? AppConstants.Pairing.remotePairingFileName : AppConstants.Pairing.lockdownPairingFileName
        return FileManager.default.documentsDirectory.appendingPathComponent(fileName)
    }

    nonisolated func hasPairingFile(for mode: PairingProtocol) -> Bool {
        return FileManager.default.fileExists(atPath: pairingFileURL(for: mode).path)
    }

    nonisolated func hasPairingFile() -> Bool {
        if let target = preferredProtocol, hasPairingFile(for: target) {
            return true
        }
        if let mode = persistedActiveProtocol, hasPairingFile(for: mode) {
            return true
        }
        let primary = defaultProtocol()
        if hasPairingFile(for: primary) {
            return true
        }
        let fallback: PairingProtocol = (primary == .rppairing) ? .lockdown : .rppairing
        if hasPairingFile(for: fallback) {
            return true
        }
        let legacyURL = FileManager.default.documentsDirectory.appendingPathComponent(AppConstants.Pairing.legacyPairingFileName)
        if FileManager.default.fileExists(atPath: legacyURL.path) {
            return true
        }
        return false
    }

    nonisolated func metadata(for mode: PairingProtocol) -> PairingFileMetadata {
        let fileURL = pairingFileURL(for: mode)
        let path = fileURL.path
        let fm = FileManager.default
        guard fm.fileExists(atPath: path) else {
            return PairingFileMetadata(exists: false, size: 0, creationDate: nil, modificationDate: nil)
        }
        let attrs = (try? fm.attributesOfItem(atPath: path)) ?? [:]
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let creation = (attrs[.creationDate] as? Date) ?? (attrs[.modificationDate] as? Date)
        let mod = attrs[.modificationDate] as? Date
        return PairingFileMetadata(exists: true, size: size, creationDate: creation, modificationDate: mod)
    }

    nonisolated func fetchPairingFile(for mode: PairingProtocol) -> String? {
        let fileURL = pairingFileURL(for: mode)
        let fm = FileManager.default
        if fm.fileExists(atPath: fileURL.path),
           let contents = try? String(contentsOf: fileURL), !contents.isEmpty 
        {
            return contents
        }
        return nil
    }

    nonisolated func fetchPairingFile(preferred: PairingProtocol? = nil) -> String? {
        // A file copied into Documents must not be hidden by a stale reset flag.
        let targetPreferred = preferred ?? preferredProtocol
        if let targetPreferred, let contents = fetchPairingFile(for: targetPreferred) {
            return contents
        }
        if let persisted = persistedActiveProtocol, let contents = fetchPairingFile(for: persisted) {
            return contents
        }
        let primary = defaultProtocol()
        if let contents = fetchPairingFile(for: primary) {
            UserDefaults.standard.activePairingProtocol = primary
            return contents
        }
        let fallback: PairingProtocol = (primary == .rppairing) ? .lockdown : .rppairing
        if let contents = fetchPairingFile(for: fallback) {
            UserDefaults.standard.activePairingProtocol = fallback
            return contents
        }
        let legacyURL = FileManager.default.documentsDirectory.appendingPathComponent(AppConstants.Pairing.legacyPairingFileName)
        if FileManager.default.fileExists(atPath: legacyURL.path),
           let contents = try? String(contentsOf: legacyURL), !contents.isEmpty {
            if let parsed = try? parse(content: contents) {
                UserDefaults.standard.activePairingProtocol = parsed.mode
            }
            return contents
        }
        return nil
    }

    nonisolated func migratePairingFilesIfNeeded() {
        let fileManager = FileManager.default
        let lockdownURL = fileManager.documentsDirectory.appendingPathComponent(AppConstants.Pairing.lockdownPairingFileName)
        let remoteURL = fileManager.documentsDirectory.appendingPathComponent(AppConstants.Pairing.remotePairingFileName)
        let legacyURL = fileManager.documentsDirectory.appendingPathComponent(AppConstants.Pairing.legacyPairingFileName)

        guard fileManager.fileExists(atPath: legacyURL.path),
              let content = try? String(contentsOf: legacyURL), !content.isEmpty else {
            return
        }

        let remotePairing = try? parse(content: content, preferred: .rppairing)
        let lockdownPairing = try? parse(content: content, preferred: .lockdown)
        let existingRemotePairing = parsedPairingFile(at: remoteURL, for: .rppairing)
        let existingLockdownPairing = parsedPairingFile(at: lockdownURL, for: .lockdown)

        if let remotePairing, let existingRemotePairing,
           !pairingFilesAreEquivalent(remotePairing, existingRemotePairing, for: .rppairing) {
            debugLog("[PairingFileManager] Existing remote pairing file differs from the legacy file; preserving legacy file.")
            return
        }
        if let lockdownPairing, let existingLockdownPairing,
           !pairingFilesAreEquivalent(lockdownPairing, existingLockdownPairing, for: .lockdown) {
            debugLog("[PairingFileManager] Existing lockdown pairing file differs from the legacy file; preserving legacy file.")
            return
        }

        if let remotePairing {
            if existingRemotePairing != nil {
                debugLog("[PairingFileManager] Preserving existing valid remote pairing file at '\(remoteURL.path)'.")
            } else {
                guard writeAndVerifyPairingFile(remotePairing, to: remoteURL) else {
                    debugLog("[PairingFileManager] Failed to migrate remote pairing file; preserving legacy file.")
                    return
                }
                debugLog("[PairingFileManager] Migrated remote pairing file to '\(remoteURL.path)'.")
            }
        }
        if let lockdownPairing {
            if existingLockdownPairing != nil {
                debugLog("[PairingFileManager] Preserving existing valid lockdown pairing file at '\(lockdownURL.path)'.")
            } else {
                guard writeAndVerifyPairingFile(lockdownPairing, to: lockdownURL) else {
                    debugLog("[PairingFileManager] Failed to migrate lockdown pairing file; preserving legacy file.")
                    return
                }
                debugLog("[PairingFileManager] Migrated lockdown pairing file to '\(lockdownURL.path)'.")
            }
        }

        let migratedProtocol: PairingProtocol?
        if #available(iOS 17.4, *), remotePairing != nil {
            migratedProtocol = .rppairing
        } else if lockdownPairing != nil {
            migratedProtocol = .lockdown
        } else {
            migratedProtocol = nil
        }
        guard let migratedProtocol else {
            debugLog("[PairingFileManager] The pairing file is either invalid or corrupted.")
            return
        }

        persistedActiveProtocol = migratedProtocol
        UserDefaults.standard.isPairingReset = false

        do {
            try fileManager.removeItem(at: legacyURL)
            debugLog("[PairingFileManager] Removed legacy pairing file '\(legacyURL.path)'.")
        } catch {
            // The migrated destination remains usable; leave the legacy copy
            // in place so a later boot can retry cleanup safely.
            debugLog("[PairingFileManager] Failed to remove legacy pairing file; retaining it as a backup: \(error)")
        }
    }

    private nonisolated func parsedPairingFile(at url: URL, for mode: PairingProtocol) -> (any PairingFile)? {
        guard let content = try? String(contentsOf: url, encoding: .utf8), !content.isEmpty else {
            return nil
        }
        return try? parse(content: content, preferred: mode)
    }

    private nonisolated func pairingFilesAreEquivalent(
        _ legacyPairing: any PairingFile,
        _ destinationPairing: any PairingFile,
        for mode: PairingProtocol
    ) -> Bool {
        return legacyPairing.mode == mode
            && destinationPairing.mode == mode
            && legacyPairing.rawData == destinationPairing.rawData
    }

    private nonisolated func writeAndVerifyPairingFile(_ pairing: any PairingFile, to url: URL) -> Bool {
        do {
            try pairing.rawContent.write(to: url, atomically: true, encoding: .utf8)
            let writtenContent = try String(contentsOf: url, encoding: .utf8)
            guard writtenContent == pairing.rawContent else {
                return false
            }
            _ = try parse(content: writtenContent, preferred: pairing.mode)
            return true
        } catch {
            debugLog("[PairingFileManager] Failed to write or verify '\(url.path)': \(error)")
            return false
        }
    }
    
    @discardableResult
    nonisolated func parse(content: String, preferred: PairingProtocol? = nil) throws -> any PairingFile {
        if let preferred = preferred {
            return try PairingFileParser.parse(content: content, preferred: preferred)
        }
        if let userPref = preferredProtocol {
            if let parsed = try? PairingFileParser.parse(content: content, preferred: userPref) {
                return parsed
            }
        }
        do {
            return try PairingFileParser.parse(content: content, preferred: nil)
        } catch PairingError.ambiguous {
            let primary = defaultProtocol()
            if let parsed = try? PairingFileParser.parse(content: content, preferred: primary) {
                return parsed
            }
            let fallback: PairingProtocol = (primary == .rppairing) ? .lockdown : .rppairing
            if let parsed = try? PairingFileParser.parse(content: content, preferred: fallback) {
                return parsed
            }
            throw PairingError.ambiguous("Unable to automatically resolve pairing protocol ambiguity.")
        }
    }

    @discardableResult
    func savePairingFile(contents: String, preferred: PairingProtocol? = nil) throws -> any PairingFile {
        let parsed = try parse(content: contents, preferred: preferred)
        let destinationURL = pairingFileURL(for: parsed.mode)
        let fm = FileManager.default
        if fm.fileExists(atPath: destinationURL.path) {
            try? fm.removeItem(at: destinationURL)
        }
        try contents.write(to: destinationURL, atomically: true, encoding: .utf8)
        debugLog("[PairingFile] Saved \(parsed.mode.rawValue) pairing file to: \(destinationURL.path)")
        UserDefaults.standard.isPairingReset = false
        persistedActiveProtocol = parsed.mode
        return parsed
    }

    func inspectPairingFile(from url: URL, preferred: PairingProtocol? = nil) throws -> (content: String, file: any PairingFile) {
        let isSecured = url.startAccessingSecurityScopedResource()
        defer {
            if isSecured {
                url.stopAccessingSecurityScopedResource()
            }
        }
        let data = try Data(contentsOf: url)
        guard let content = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        let parsed = try parse(content: content, preferred: preferred)
        return (content, parsed)
    }

    func importPairingFile(from url: URL, preferred: PairingProtocol? = nil) throws {
        let (content, parsed) = try inspectPairingFile(from: url, preferred: preferred)
        let modeToSave = preferred ?? parsed.mode
        let saved = try savePairingFile(contents: content, preferred: modeToSave)
        persistedActiveProtocol = saved.mode
    }

    func deletePairingFile(for mode: PairingProtocol) {
        let fileURL = pairingFileURL(for: mode)
        let fm = FileManager.default
        if fm.fileExists(atPath: fileURL.path) {
            try? fm.removeItem(at: fileURL)
            debugLog("[PairingFile] Deleted \(mode.rawValue) pairing file: \(fileURL.path)")
        }
        if mode == persistedActiveProtocol {
            persistedActiveProtocol = nil
        }
    }

    func resetAllPairingFiles() {
        let fm = FileManager.default
        let files = [
            AppConstants.Pairing.lockdownPairingFileName,
            AppConstants.Pairing.remotePairingFileName,
            AppConstants.Pairing.legacyPairingFileName
        ]
        for name in files {
            let path = fm.documentsDirectory.appendingPathComponent(name)
            if fm.fileExists(atPath: path.path) {
                try? fm.removeItem(at: path)
            }
        }
        UserDefaults.standard.isPairingReset = true
        persistedActiveProtocol = nil
        debugLog("[PairingFile] Reset all pairing files.")
    }
}
