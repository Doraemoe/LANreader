import Foundation
import Puppy

enum LogStorage {
    static let logDirectoryName = "logs"
    static let logFileName = "app.log"
    static let defaultRotationConfig = RotationConfig(
        suffixExtension: .numbering,
        maxFileSize: 512 * 1024,
        maxArchivedFilesCount: 1
    )

    static func defaultApplicationSupportURL() throws -> URL {
        try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
    }

    static func defaultLogsDirectoryURL() throws -> URL {
        try defaultApplicationSupportURL()
            .appendingPathComponent(logDirectoryName, conformingTo: .folder)
    }

    static func prepareLogFileURL(applicationSupportURL: URL? = nil) throws -> URL {
        let appSupport = try applicationSupportURL ?? defaultApplicationSupportURL()
        let logsDirectory = appSupport.appendingPathComponent(logDirectoryName, conformingTo: .folder)
        try PageStorage.excludeFromBackup(logsDirectory)

        let logFileURL = logsDirectory.appendingPathComponent(logFileName, conformingTo: .log)
        // Builds before persistent logs wrote a single-session log here.
        try? FileManager.default.removeItem(at: appSupport.appendingPathComponent(logFileName, conformingTo: .log))
        return logFileURL
    }

    static func makeFileRotationLogger(
        fileURL: URL,
        rotationConfig: RotationConfig = defaultRotationConfig
    ) throws -> FileRotationLogger {
        try FileRotationLogger(
            "com.jif.LANreader.file",
            logLevel: .info,
            logFormat: LogFormatter(),
            fileURL: fileURL,
            rotationConfig: rotationConfig,
            writeMode: .print
        )
    }

    // Oldest first. The rotation config keeps at most one archived file.
    static func logFileURLs(in logsDirectory: URL) -> [URL] {
        let activeURL = logsDirectory.appendingPathComponent(logFileName, conformingTo: .log)
        let archivedURL = logsDirectory.appendingPathComponent("\(logFileName).1")
        return [archivedURL, activeURL].filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    static func readCombinedLog(in logsDirectory: URL? = nil) throws -> String {
        let directory = try logsDirectory ?? defaultLogsDirectoryURL()
        var combined = ""
        for url in logFileURLs(in: directory) {
            guard let data = try? Data(contentsOf: url), !data.isEmpty else {
                continue
            }
            if let last = combined.last, !last.isNewline {
                combined.append("\n")
            }
            // Lossy decoding preserves crash logs if truncated UTF-8 bytes exist.
            // swiftlint:disable:next optional_data_string_conversion
            combined.append(String(decoding: data, as: UTF8.self))
        }
        return combined
    }
}
