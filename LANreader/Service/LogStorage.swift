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
        let legacyLogURL = appSupport.appendingPathComponent(logFileName, conformingTo: .log)
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: legacyLogURL.path) {
            if fileManager.fileExists(atPath: logFileURL.path) {
                try? fileManager.removeItem(at: legacyLogURL)
            } else {
                try? fileManager.moveItem(at: legacyLogURL, to: logFileURL)
            }
        }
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

    static func logFileURLs(in logsDirectory: URL) -> [URL] {
        let fileManager = FileManager.default
        let contents = (try? fileManager.contentsOfDirectory(
            at: logsDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []

        let archivePrefix = "\(logFileName)."
        let archived = contents.compactMap { url -> (Int, URL)? in
            let name = url.lastPathComponent
            guard name.hasPrefix(archivePrefix),
                  let generation = Int(name.dropFirst(archivePrefix.count)),
                  generation > 0 else {
                return nil
            }
            return (generation, url)
        }
        .sorted { $0.0 > $1.0 }
        .map(\.1)

        let activeURL = logsDirectory.appendingPathComponent(logFileName, conformingTo: .log)
        if fileManager.fileExists(atPath: activeURL.path) {
            return archived + [activeURL]
        }
        return archived
    }

    static func readCombinedLog(in logsDirectory: URL? = nil) throws -> String {
        let directory = try logsDirectory ?? defaultLogsDirectoryURL()
        let urls = logFileURLs(in: directory)
        var combined = ""
        for url in urls {
            guard let data = try? Data(contentsOf: url), !data.isEmpty else {
                continue
            }
            // Lossy decoding preserves crash logs if truncated UTF-8 bytes exist.
            // swiftlint:disable:next optional_data_string_conversion
            let segment = String(decoding: data, as: UTF8.self)
            guard !segment.isEmpty else {
                continue
            }
            if !combined.isEmpty, let last = combined.last, !last.isNewline {
                combined.append("\n")
            }
            combined.append(segment)
        }
        return combined
    }
}
