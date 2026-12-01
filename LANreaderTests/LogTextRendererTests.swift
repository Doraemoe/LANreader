import Puppy
import UIKit
import XCTest
@testable import LANreader

final class LogTextRendererTests: LANreaderTestCase {
    // Puppy writes CRLF line endings and "\r\n" is a single Swift Character,
    // so every entry must still be highlighted independently.
    func testEachCarriageReturnSeparatedEntryIsHighlighted() {
        let log = [
            "timestamp=2026-07-29T11:00:00.000+10:00 level=info logger=a location=b#L.1 function=c() message=first",
            "timestamp=2026-07-29T11:00:01.000+10:00 level=error logger=a location=b#L.2 function=c() message=second"
        ].joined(separator: "\r\n") + "\r\n"

        let attributed = LogTextRenderer.attributedLog(from: log)

        XCTAssertEqual(levelValueColors(in: attributed), [.systemBlue, .systemRed])
    }

    func testLineFeedSeparatedEntriesAreHighlighted() {
        let log = [
            "timestamp=2026-07-29T11:00:00.000+10:00 level=warning logger=a location=b#L.1 function=c() message=first",
            "timestamp=2026-07-29T11:00:01.000+10:00 level=info logger=a location=b#L.2 function=c() message=second"
        ].joined(separator: "\n")

        let attributed = LogTextRenderer.attributedLog(from: log)

        XCTAssertEqual(levelValueColors(in: attributed), [.systemOrange, .systemBlue])
    }

    func testRenderedTextPreservesEveryEntry() {
        let log = "level=info message=first\r\nlevel=info message=second\r\n"

        let rendered = LogTextRenderer.attributedLog(from: log).string

        XCTAssertEqual(
            rendered.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline),
            ["level=info message=first", "level=info message=second"]
        )
    }

    private func levelValueColors(in attributed: NSAttributedString) -> [UIColor] {
        var colors: [UIColor] = []
        let text = attributed.string as NSString

        attributed.enumerateAttribute(
            .foregroundColor,
            in: NSRange(location: 0, length: attributed.length)
        ) { value, range, _ in
            guard let color = value as? UIColor else { return }
            guard levelValues(in: text).contains(text.substring(with: range)) else { return }
            colors.append(color)
        }

        return colors
    }

    private func levelValues(in text: NSString) -> Set<String> {
        ["trace", "debug", "info", "notice", "warning", "warn", "error", "critical", "fatal"]
            .filter { text.contains("level=\($0)") }
            .reduce(into: Set<String>()) { $0.insert($1) }
    }
}

final class LogStorageTests: LANreaderTestCase {
    private var tempDirectory: URL!

    override func setUp() async throws {
        try await super.setUp()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LogStorageTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        tempDirectory = nil
        try await super.tearDown()
    }

    func testPrepareLogFileURLCreatesBackupExcludedDirectoryAndMigratesLegacyLog() throws {
        let legacyURL = tempDirectory.appendingPathComponent(LogStorage.logFileName, conformingTo: .log)
        try Data("legacy-session\n".utf8).write(to: legacyURL)

        let logFileURL = try LogStorage.prepareLogFileURL(applicationSupportURL: tempDirectory)
        let logsDirectory = logFileURL.deletingLastPathComponent()

        XCTAssertEqual(logsDirectory.lastPathComponent, LogStorage.logDirectoryName)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyURL.path))
        XCTAssertEqual(try String(contentsOf: logFileURL, encoding: .utf8), "legacy-session\n")

        let values = try logsDirectory.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
    }

    func testFileRotationLoggerAppendsAcrossReinitializationWithoutDeletingPreviousLogs() throws {
        let firstURL = try LogStorage.prepareLogFileURL(applicationSupportURL: tempDirectory)
        let firstLogger = try LogStorage.makeFileRotationLogger(fileURL: firstURL)
        var firstPuppy = Puppy()
        firstPuppy.add(firstLogger)
        firstPuppy.info("session-one-entry")
        firstLogger.flush(firstURL)

        let secondURL = try LogStorage.prepareLogFileURL(applicationSupportURL: tempDirectory)
        XCTAssertEqual(secondURL, firstURL)
        let secondLogger = try LogStorage.makeFileRotationLogger(fileURL: secondURL)
        var secondPuppy = Puppy()
        secondPuppy.add(secondLogger)
        secondPuppy.info("session-two-entry")
        secondLogger.flush(secondURL)

        let combined = try LogStorage.readCombinedLog(in: secondURL.deletingLastPathComponent())
        let firstRange = try XCTUnwrap(combined.range(of: "session-one-entry"))
        let secondRange = try XCTUnwrap(combined.range(of: "session-two-entry"))
        XCTAssertLessThan(firstRange.lowerBound, secondRange.lowerBound)
    }

    func testFileRotationLoggerRotatesAtMaxFileSizeAndReadCombinedLogOrdersOldestFirst() throws {
        let logFileURL = try LogStorage.prepareLogFileURL(applicationSupportURL: tempDirectory)
        let logsDirectory = logFileURL.deletingLastPathComponent()
        let config = RotationConfig(suffixExtension: .numbering, maxFileSize: 300, maxArchivedFilesCount: 1)
        let logger = try LogStorage.makeFileRotationLogger(fileURL: logFileURL, rotationConfig: config)
        var puppy = Puppy()
        puppy.add(logger)

        for index in 1...3 {
            puppy.info("entry-\(index)-\(String(repeating: "x", count: 40))")
        }
        logger.flush(logFileURL)

        let files = LogStorage.logFileURLs(in: logsDirectory)
        XCTAssertEqual(files.map(\.lastPathComponent), ["app.log.1", "app.log"])

        let combined = try LogStorage.readCombinedLog(in: logsDirectory)
        let archivedText = try String(contentsOf: files[0], encoding: .utf8)
        let activeText = try String(contentsOf: files[1], encoding: .utf8)
        XCTAssertFalse(archivedText.isEmpty)
        XCTAssertFalse(activeText.isEmpty)
        XCTAssertTrue(combined.hasPrefix(archivedText))
        XCTAssertTrue(combined.hasSuffix(activeText))
    }

    func testReadCombinedLogReturnsEmptyStringWhenNoLogFilesExist() throws {
        let missingDirectory = tempDirectory.appendingPathComponent("missing-logs", conformingTo: .folder)
        XCTAssertEqual(try LogStorage.readCombinedLog(in: missingDirectory), "")
    }

    func testReadCombinedLogPreservesFileContainingInvalidUTF8Bytes() throws {
        let archivedURL = tempDirectory.appendingPathComponent("app.log.1")
        let activeURL = tempDirectory.appendingPathComponent(LogStorage.logFileName, conformingTo: .log)

        try Data("archived-line\n".utf8).write(to: archivedURL)
        var activeData = Data("before-crash\n".utf8)
        activeData.append(contentsOf: [0xE4, 0xB8])
        activeData.append(Data("\nafter-restart\n".utf8))
        try activeData.write(to: activeURL)

        let combined = try LogStorage.readCombinedLog(in: tempDirectory)

        let archivedRange = try XCTUnwrap(combined.range(of: "archived-line"))
        let beforeRange = try XCTUnwrap(combined.range(of: "before-crash"))
        let afterRange = try XCTUnwrap(combined.range(of: "after-restart"))
        XCTAssertTrue(combined.contains("\u{FFFD}"))
        XCTAssertLessThan(archivedRange.lowerBound, beforeRange.lowerBound)
        XCTAssertLessThan(beforeRange.lowerBound, afterRange.lowerBound)
    }
}
