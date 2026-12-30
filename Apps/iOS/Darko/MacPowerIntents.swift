import AppIntents
import DarkoSync
import Foundation
import GlassActWire

struct MacEntity: AppEntity, Equatable {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Mac"
    static let defaultQuery = SavedMacQuery()

    let id: String
    let name: String
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }

    init(_ record: HostRecordV1) {
        id = record.fp
        name = record.name.isEmpty ? "Mac" : record.name
    }
}

struct SavedMacQuery: EntityStringQuery {
    @MainActor func entities(for identifiers: [MacEntity.ID]) async throws -> [MacEntity] {
        let saved = MacPower.savedMacs().map(MacEntity.init)
        return identifiers.compactMap { id in saved.first { $0.id == id } }
    }

    @MainActor func entities(matching string: String) async throws -> [MacEntity] {
        MacPower.savedMacs().map(MacEntity.init).filter { $0.name.localizedStandardContains(string) }
    }

    @MainActor func suggestedEntities() async throws -> [MacEntity] {
        MacPower.savedMacs().map(MacEntity.init)
    }
}

/// SwiftUI delivers this to one window before it comes forward. Prefer the window already showing this Mac.
struct OpenMacIntent: OpenIntent, TargetContentProvidingIntent {
    static let title: LocalizedStringResource = "Open Mac"
    static let supportedModes: IntentModes = .foreground
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Mac") var target: MacEntity

    var contentIdentifier: String { Self.identifier(target.id) }

    static func identifier(_ fingerprint: String) -> String {
        "darko.mac." + HostRecordV1.canonicalFingerprint(fingerprint)
    }
}

struct LockMacIntent: AppIntent {
    static let title: LocalizedStringResource = "Lock Mac"
    static let openAppWhenRun = false
    static let supportedModes: IntentModes = .background
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Mac") var mac: MacEntity?

    func perform() async throws -> some IntentResult & ProvidesDialog {
        try await performMacCommand(.lock, selected: mac, parameter: $mac)
    }
}

struct SleepMacIntent: AppIntent {
    static let title: LocalizedStringResource = "Sleep Mac"
    static let openAppWhenRun = false
    static let supportedModes: IntentModes = .background
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Mac") var mac: MacEntity?

    func perform() async throws -> some IntentResult & ProvidesDialog {
        try await performMacCommand(.sleep, selected: mac, parameter: $mac)
    }
}

@MainActor
private func performMacCommand(_ command: MacCommand, selected: MacEntity?, parameter: IntentParameter<MacEntity?>)
    async throws -> some IntentResult & ProvidesDialog {
    let saved = MacPower.savedMacs()
    guard !saved.isEmpty else { return .result(dialog: "Save a Mac in Darko Display first.") }
    let target: HostRecordV1
    if let selected {
        guard let record = saved.first(where: { $0.fp == selected.id }) else {
            return .result(dialog: "That Mac is no longer saved.")
        }
        target = record
    } else if saved.count == 1 {
        target = saved[0]
    } else {
        let choice = try await parameter.requestDisambiguation(among: saved.map(MacEntity.init), dialog: "Which Mac?")
        guard let record = saved.first(where: { $0.fp == choice.id }) else {
            return .result(dialog: "That Mac is no longer saved.")
        }
        target = record
    }
    let result = await MacPower.send(command, to: target)
    return .result(dialog: "\(result.message)")
}

struct MacPowerShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: OpenMacIntent(), phrases: [
            "Open my Mac with \(.applicationName)",
            "Open \(\.$target) with \(.applicationName)",
        ], shortTitle: "Open Mac", systemImageName: "desktopcomputer")
        AppShortcut(intent: LockMacIntent(), phrases: [
            "Lock my Mac with \(.applicationName)",
            "Lock \(\.$mac) with \(.applicationName)",
            "Lock my Mac with \(.applicationName) Display",
        ], shortTitle: "Lock Mac", systemImageName: "lock")
        AppShortcut(intent: SleepMacIntent(), phrases: [
            "Put my Mac to sleep with \(.applicationName)",
            "Put \(\.$mac) to sleep with \(.applicationName)",
            "Put \(\.$mac) to sleep with \(.applicationName) Display",
        ], shortTitle: "Sleep Mac", systemImageName: "moon")
    }
}
