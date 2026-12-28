import Foundation
import os.log

// MARK: - Categorized Logger

struct MWBLog: Sendable {
    let logger: Logger
    let category: String
}

extension MWBLog {
    static let network = MWBLog(
        logger: Logger(subsystem: "com.mwb.client", category: "Network"), category: "Network")
    static let coordinator = MWBLog(
        logger: Logger(subsystem: "com.mwb.client", category: "Coordinator"), category: "Coordinator")
}

// MARK: - Log Entry Model

enum LogLevel: String, Sendable {
    case debug
    case info
    case warning
    case error
}

struct LogEntry: Identifiable, Sendable {
    let id = UUID()
    let timestamp: Date
    let category: String
    let level: LogLevel
    let message: String
}

// MARK: - In-Memory Log Store

@MainActor
@Observable
final class InMemoryLogStore {
    static let shared = InMemoryLogStore()

    private static let maxEntries = 500

    private(set) var entries: [LogEntry] = []

    private init() {}

    func append(_ entry: LogEntry) {
        entries.append(entry)
        if entries.count > Self.maxEntries {
            entries.removeFirst(entries.count - Self.maxEntries)
        }
    }

    func clear() {
        entries.removeAll()
    }
}

@MainActor
func mwbInfo(_ log: MWBLog, _ message: String) {
    log.logger.info("\(message, privacy: .private)")
    InMemoryLogStore.shared.append(
        LogEntry(timestamp: Date(), category: log.category, level: .info, message: message))
}

@MainActor
func mwbWarning(_ log: MWBLog, _ message: String) {
    log.logger.warning("\(message, privacy: .private)")
    InMemoryLogStore.shared.append(
        LogEntry(timestamp: Date(), category: log.category, level: .warning, message: message))
}
