//  Created 22/8/20.

import XCTest
import ComposableArchitecture
import OHHTTPStubs
import OHHTTPStubsSwift
import os
import UIKit
import ImageIO
import UniformTypeIdentifiers
import Darwin
@testable import LANreader

class LANreaderTests: LANreaderTestCase {

    private var tempDirectory: URL!

    override func setUpWithError() throws {
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: tempDirectory,
            withIntermediateDirectories: true,
            attributes: nil
        )
    }

    override func tearDownWithError() throws {
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        tempDirectory = nil
    }

    func testStorePreviewImageRejectsNonImageData() throws {
        let previewURL = tempDirectory.appendingPathComponent("preview.jpg")
        let service = ImageService.shared

        let errorPage = Data("<html>Unauthorized</html>".utf8)

        XCTAssertFalse(service.storePreviewImage(imageData: errorPage, destinationUrl: previewURL))
        XCTAssertFalse(FileManager.default.fileExists(atPath: previewURL.path(percentEncoded: false)))
    }

    func testStorePageImageRejectsNonImagePayloads() throws {
        let source = tempDirectory.appendingPathComponent("download.tmp")
        let folder = tempDirectory.appendingPathComponent("pages")
        let payloads = [
            Data(), Data("<html>Unauthorized</html>".utf8), Data("{\"error\":\"failed\"}".utf8)
        ]
        for payload in payloads {
            try payload.write(to: source)
            XCTAssertNil(ImageService.shared.storePageImage(
                imageUrl: source, destinationUrl: folder, pageNumber: "1"
            ))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testStorePageImageAcceptsImagesWithDataAfterEndMarker() throws {
        let source = tempDirectory.appendingPathComponent("download.tmp")
        let folder = tempDirectory.appendingPathComponent("pages")
        let trailer = Data("trailing metadata".utf8) + Data(repeating: 0, count: 64)
        for image in [makeTransparentPNGData(), makeJPEGData(color: .red)] {
            try (image + trailer).write(to: source)

            XCTAssertNotNil(ImageService.shared.storePageImage(
                imageUrl: source, destinationUrl: folder, pageNumber: "1"
            ))
        }
    }

    func testValidStoredPageNumbersCountsOnlyDistinctReadableImagesInRange() throws {
        let good = makeJPEGData(color: .blue)
        for filename in ["0.jpg", "1.jpg", "1.png", "4.jpg"] {
            try good.write(to: tempDirectory.appendingPathComponent(filename))
        }
        try Data("error".utf8).write(to: tempDirectory.appendingPathComponent("2.jpg"))
        try Data("{\"error\":\"failed\"}".utf8).write(to: tempDirectory.appendingPathComponent("3.jpg"))
        XCTAssertEqual(ImageService.shared.validStoredPageNumbers(folderUrl: tempDirectory, totalPages: 3), [1])
    }

    func testStoredPageNumbersCountsStoredPagesByName() throws {
        let good = makeJPEGData(color: .blue)
        for filename in ["0.jpg", "1.jpg", "2.png", "4.jpg", "cover.jpg"] {
            try good.write(to: tempDirectory.appendingPathComponent(filename))
        }
        XCTAssertEqual(ImageService.shared.storedPageNumbers(folderUrl: tempDirectory, totalPages: 3), [1, 2])
    }

    func testTranslationSettingsLoadDefaultsMatchConfigViewState() {
        let suite = "TranslationDefaults-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let configState = withDependencies {
            $0.defaultAppStorage = defaults
        } operation: {
            TranslationConfigFeature.State()
        }
        let loaded = TranslationSettings.load(from: defaults)

        XCTAssertEqual(loaded.url, configState.translationUrl)
        XCTAssertEqual(loaded.service, configState.translationService)
        XCTAssertEqual(loaded.targetLang, configState.translationLanguage)
        XCTAssertEqual(loaded.unclipRatio, configState.unclipRatio)
        XCTAssertEqual(loaded.unclipRatio, 2.3)
        XCTAssertEqual(loaded.boxThreshold, configState.boxThreshold)
        XCTAssertEqual(loaded.maskDilationOffset, configState.maskDilationOffset)
        XCTAssertEqual(loaded.detectionResolution, configState.detectionResolution)
        XCTAssertEqual(loaded.textDetector, configState.textDetector)
        XCTAssertEqual(loaded.renderTextDirection, configState.renderTextDirection)
        XCTAssertEqual(loaded.inpaintingSize, configState.inpaintingSize)
        XCTAssertEqual(loaded.inpainter, configState.inpainter)
    }

    @MainActor
    func testTranslationSettingsRoundTripsConfigViewStateAndEncodesConfig() throws {
        let suite = "TranslationRoundTrip-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let configState = withDependencies {
            $0.defaultAppStorage = defaults
        } operation: {
            TranslationConfigFeature.State()
        }
        configState.$translationUrl.withLock { $0 = "https://translate.example" }
        configState.$translationService.withLock { $0 = .chatgpt }
        configState.$translationLanguage.withLock { $0 = .ENG }
        configState.$unclipRatio.withLock { $0 = 1.8 }
        configState.$boxThreshold.withLock { $0 = 0.55 }
        configState.$maskDilationOffset.withLock { $0 = 42 }
        configState.$detectionResolution.withLock { $0 = .res2048 }
        configState.$textDetector.withLock { $0 = .ctd }
        configState.$renderTextDirection.withLock { $0 = .vertical }
        configState.$inpaintingSize.withLock { $0 = .size1024 }
        configState.$inpainter.withLock { $0 = .lama_mpe }

        let loaded = TranslationSettings.load(from: defaults)
        XCTAssertEqual(loaded.url, "https://translate.example")
        XCTAssertEqual(loaded.service, .chatgpt)
        XCTAssertEqual(loaded.targetLang, .ENG)
        XCTAssertEqual(loaded.unclipRatio, 1.8)
        XCTAssertEqual(loaded.boxThreshold, 0.55)
        XCTAssertEqual(loaded.maskDilationOffset, 42)
        XCTAssertEqual(loaded.detectionResolution, .res2048)
        XCTAssertEqual(loaded.textDetector, .ctd)
        XCTAssertEqual(loaded.renderTextDirection, .vertical)
        XCTAssertEqual(loaded.inpaintingSize, .size1024)
        XCTAssertEqual(loaded.inpainter, .lama_mpe)

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let json = try JSONSerialization.jsonObject(
            with: encoder.encode(loaded.toTranslatorConfig())
        ) as? [String: Any]
        let detector = json?["detector"] as? [String: Any]
        let translator = json?["translator"] as? [String: Any]
        XCTAssertEqual(detector?["unclip_ratio"] as? Double, 1.8)
        XCTAssertEqual(translator?["target_lang"] as? String, "ENG")
    }

    func testTranslatorServiceUsesPassedSettingsAndIgnoresGlobalDefaults() async throws {
        UserDefaults.standard.set("https://global.invalid", forKey: SettingsKey.translationUrl)
        UserDefaults.standard.set(0.0, forKey: SettingsKey.translationUnclipRatio)
        let imageFile = tempDirectory.appendingPathComponent("source.jpg")
        try makeJPEGData(color: .blue).write(to: imageFile)

        let service = TranslatorService()
        let emptyStream = await service.translatePage(original: imageFile, settings: TranslationSettings(url: "   "))
        XCTAssertNil(emptyStream)

        let expected = makeJPEGData(color: .green), payload = makeTranslationCompletedFrame(data: expected)
        let captured = OSAllocatedUnfairLock<(URL?, Data?)>(initialState: (nil, nil))
        stub(condition: isHost("passed.example") && isPath("/translate/with-form/image/stream")) { @Sendable req in
            captured.withLock { $0 = (req.url, req.ohhttpStubs_httpBody) }
            return HTTPStubsResponse(data: payload, statusCode: 200, headers: nil)
        }
        let maybeStream = await service.translatePage(
            original: imageFile, settings: TranslationSettings(url: "https://passed.example", targetLang: .ENG)
        )
        let stream = try XCTUnwrap(maybeStream)
        var completed: Data?
        for try await status in stream { if case let .completed(data) = status { completed = data } }
        let (requestURL, requestBody) = captured.withLock { $0 }
        XCTAssertEqual(requestURL?.absoluteString, "https://passed.example/translate/with-form/image/stream")
        XCTAssertEqual(completed, expected)
        let config = try XCTUnwrap(extractTranslationConfigJSON(from: requestBody))
        XCTAssertEqual((config["detector"] as? [String: Any])?["unclip_ratio"] as? Double, 2.3)
        XCTAssertEqual((config["translator"] as? [String: Any])?["target_lang"] as? String, "ENG")
    }

    @MainActor
    func testPageFeatureTranslationUsesUnifiedSettingsFromAppStorage() async throws {
        let suite = "PageFeatureTranslation-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set(true, forKey: SettingsKey.translationEnabled)
        defaults.set("https://translator.localhost", forKey: SettingsKey.translationUrl)

        let originalData = makeJPEGData(color: .blue)
        let translatedData = makeJPEGData(color: .green)
        let capturedConfigData = OSAllocatedUnfairLock<Data?>(initialState: nil)

        stub(condition: isHost("localhost") && isPath("/translate-page/1")) { @Sendable _ in
            HTTPStubsResponse(data: originalData, statusCode: 200, headers: ["Content-Type": "image/jpeg"])
        }
        let payload = makeTranslationCompletedFrame(data: translatedData)
        stub(
            condition: isHost("translator.localhost") && isPath("/translate/with-form/image/stream")
        ) { @Sendable req in
            capturedConfigData.withLock { $0 = extractTranslationConfigData(from: req.ohhttpStubs_httpBody) }
            return HTTPStubsResponse(
                data: payload,
                statusCode: 200,
                headers: ["Content-Type": "application/octet-stream"]
            )
        }

        let archiveId = "page-translation-\(UUID().uuidString)"
        let state = withDependencies {
            $0.defaultAppStorage = defaults
        } operation: {
            PageFeature.State(archiveId: archiveId, pageId: "/translate-page/1", pageNumber: 1)
        }
        if let folder = state.folder {
            addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        }

        let store = withDependencies {
            $0.defaultAppStorage = defaults
            $0.lanraragiService = LANraragiService(
                connection: ServerConnection(url: TestServer.url, apiKey: TestServer.apiKey),
                backgroundSessionConfiguration: .ephemeral
            )
            $0.translatorService = TranslatorService()
        } operation: { TestStore(initialState: state) { PageFeature() } }
        store.timeout = .seconds(5)
        store.exhaustivity = .off

        await store.send(.load(true))
        await store.receive(\.storedImageResolved)
        await store.finish()

        let configData = try XCTUnwrap(capturedConfigData.withLock { $0 })
        let configJSON = try JSONSerialization.jsonObject(with: configData) as? [String: Any]
        XCTAssertEqual((configJSON?["detector"] as? [String: Any])?["unclip_ratio"] as? Double, 2.3)
        let storedURL = try XCTUnwrap(store.state.storedImageURL)
        XCTAssertEqual(try Data(contentsOf: storedURL), translatedData)
    }

    func testReadingSessionPagesLiveInCachesAndOfflineCachesAreExcludedFromBackup() throws {
        let sessionFolder = try XCTUnwrap(PageStorage.downloadPath)
        let cachesFolder = try FileManager.default.url(
            for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: false
        )
        XCTAssertEqual(sessionFolder.deletingLastPathComponent().standardizedFileURL, cachesFolder.standardizedFileURL)

        let cacheFolder = try XCTUnwrap(PageStorage.cachePath)
        let values = try cacheFolder.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
    }

    func testExcludeFromBackupCreatesAndMarksFolder() throws {
        let folder = tempDirectory.appendingPathComponent("cached", conformingTo: .folder)

        try PageStorage.excludeFromBackup(folder)

        let values = try folder.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
    }

    func testStaleLaunchItemsSkipPagesDownloadedAfterLaunch() throws {
        let fileManager = FileManager.default
        let temporaryFolder = tempDirectory.appendingPathComponent("tmp", conformingTo: .folder)
        let sessionFolder = tempDirectory.appendingPathComponent("current session", conformingTo: .folder)
        let legacyFolder = tempDirectory.appendingPathComponent("legacy session", conformingTo: .folder)
        let oldPage = sessionFolder.appendingPathComponent("archive/1.jpg")
        for folder in [temporaryFolder, oldPage.deletingLastPathComponent(), legacyFolder] {
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data("old".utf8).write(to: temporaryFolder.appendingPathComponent("download.tmp"))
        try makeJPEGData(color: .blue).write(to: oldPage)

        let staleItems = PageStorage.takeStaleItems(
            temporaryFolder: temporaryFolder,
            sessionFolder: sessionFolder,
            legacySessionFolder: legacyFolder
        )
        XCTAssertFalse(fileManager.fileExists(atPath: sessionFolder.path))
        let newPage = sessionFolder.appendingPathComponent("archive/1.jpg")
        try fileManager.createDirectory(at: newPage.deletingLastPathComponent(), withIntermediateDirectories: true)
        try makeJPEGData(color: .red).write(to: newPage)

        PageStorage.remove(staleItems)

        XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: temporaryFolder.path), [])
        XCTAssertFalse(fileManager.fileExists(atPath: legacyFolder.path))
        XCTAssertTrue(fileManager.fileExists(atPath: newPage.path))
    }

    func testSuccessfulPageReplacementRemovesInvalidAndOlderFormats() throws {
        let source = tempDirectory.appendingPathComponent("download.tmp")
        let folder = tempDirectory.appendingPathComponent("pages")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("error".utf8).write(to: folder.appendingPathComponent("1.img"))
        try makeJPEGData(color: .blue).write(to: folder.appendingPathComponent("1.jpg"))
        let replacement = makeTransparentPNGData()
        try replacement.write(to: source)
        let stored = try XCTUnwrap(ImageService.shared.storePageImage(
            imageUrl: source, destinationUrl: folder, pageNumber: "1"
        ))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["1.png"])
        XCTAssertEqual(ImageService.shared.storedImagePath(folderUrl: folder, pageNumber: "1"), stored)
        XCTAssertEqual(try Data(contentsOf: stored), replacement)
    }

    func testPageStorageKeepsNewImageWhenFolderURLHasABaseURL() throws {
        let source = tempDirectory.appendingPathComponent("download.tmp")
        let folder = try XCTUnwrap(URL(string: "current%20session/pages/", relativeTo: tempDirectory))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("error".utf8).write(to: folder.appendingPathComponent("1.img"))
        let good = makeJPEGData(color: .blue)
        try good.write(to: source)

        let stored = try XCTUnwrap(ImageService.shared.storePageImage(
            imageUrl: source, destinationUrl: folder, pageNumber: "1"
        ))

        XCTAssertEqual(try Data(contentsOf: stored), good)
        let lookup = try XCTUnwrap(ImageService.shared.storedImagePath(folderUrl: folder, pageNumber: "1"))
        XCTAssertEqual(try Data(contentsOf: lookup), good)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["1.jpg"])
    }

    func testStorePreviewImageWritesPreviewForCompleteJPEGData() throws {
        let previewURL = tempDirectory.appendingPathComponent("preview.jpg")
        let service = ImageService.shared
        let imageData = makeJPEGData(color: .systemGreen)

        XCTAssertTrue(
            service.storePreviewImage(
                imageData: imageData,
                destinationUrl: previewURL
            )
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: previewURL.path(percentEncoded: false)))
        XCTAssertEqual(try Data(contentsOf: previewURL), imageData)
    }

    func testGeneratePreviewImageWritesBoundedJPEGForTransparentPNG() throws {
        let sourceURL = tempDirectory.appendingPathComponent("source.png")
        let previewURL = tempDirectory.appendingPathComponent("preview.jpg")
        let service = ImageService.shared

        try makeTransparentPNGData().write(to: sourceURL, options: .atomic)

        XCTAssertTrue(
            service.generatePreviewImage(
                sourceUrl: sourceURL,
                destinationUrl: previewURL,
                maxPixelSize: 64
            )
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: previewURL.path(percentEncoded: false)))

        let previewData = try Data(contentsOf: previewURL)
        XCTAssertTrue(previewData.starts(with: [0xFF, 0xD8]))

        let imageSource = CGImageSourceCreateWithURL(previewURL as CFURL, nil)
        let properties = CGImageSourceCopyPropertiesAtIndex(imageSource!, 0, nil) as? [CFString: Any]
        let width = properties?[kCGImagePropertyPixelWidth] as? Int
        let height = properties?[kCGImagePropertyPixelHeight] as? Int
        XCTAssertEqual(width, 64)
        XCTAssertEqual(height, 32)
    }

    func testSplitImageCropsWideImageHalves() throws {
        let sourceURL = tempDirectory.appendingPathComponent("wide.png")
        let service = ImageService.shared

        try makeWidePNGData().write(to: sourceURL, options: .atomic)

        XCTAssertTrue(service.shouldSplitWideImage(imageUrl: sourceURL))

        let leftImage = try XCTUnwrap(service.splitImage(imageUrl: sourceURL, side: .left))
        let rightImage = try XCTUnwrap(service.splitImage(imageUrl: sourceURL, side: .right))

        XCTAssertEqual(leftImage.cgImage?.width, 60)
        XCTAssertEqual(leftImage.cgImage?.height, 60)
        XCTAssertEqual(rightImage.cgImage?.width, 60)
        XCTAssertEqual(rightImage.cgImage?.height, 60)
        // The fixture is red on the left and blue on the right, so swapped crops show the wrong half.
        let leftCenter = try XCTUnwrap(centerPixel(of: leftImage))
        let rightCenter = try XCTUnwrap(centerPixel(of: rightImage))
        XCTAssertGreaterThan(leftCenter.red, leftCenter.blue)
        XCTAssertGreaterThan(rightCenter.blue, rightCenter.red)
    }

    func testStorePageImageUsesDetectedTypeForDownloadedTempFile() throws {
        let sourceURL = tempDirectory.appendingPathComponent("download.tmp")
        let service = ImageService.shared
        let imageData = makeJPEGData(color: .systemPurple)

        try imageData.write(to: sourceURL, options: .atomic)

        XCTAssertNotNil(
            service.storePageImage(
                imageUrl: sourceURL,
                destinationUrl: tempDirectory,
                pageNumber: "8"
            )
        )

        let storedURL = try XCTUnwrap(service.storedImagePath(folderUrl: tempDirectory, pageNumber: "8"))
        XCTAssertEqual(storedURL.pathExtension, "jpg")
        XCTAssertEqual(try Data(contentsOf: storedURL), imageData)
    }

    func testStorePageImageUsesStoredPathForSplitDecisionWhenSourceHasNoExtension() throws {
        let sourceDirectory = tempDirectory.appendingPathComponent("downloads", isDirectory: true)
        let destinationDirectory = tempDirectory.appendingPathComponent("pages", isDirectory: true)
        let sourceURL = sourceDirectory.appendingPathComponent("9")
        let service = ImageService.shared
        let imageData = makeWidePNGData()

        try FileManager.default.createDirectory(
            at: sourceDirectory,
            withIntermediateDirectories: true,
            attributes: nil
        )
        try imageData.write(to: sourceURL, options: .atomic)

        XCTAssertNotNil(
            service.storePageImage(
                imageUrl: sourceURL,
                destinationUrl: destinationDirectory,
                pageNumber: "9"
            )
        )

        let storedURL = try XCTUnwrap(service.storedImagePath(folderUrl: destinationDirectory, pageNumber: "9"))
        XCTAssertEqual(storedURL.pathExtension, "png")
        XCTAssertEqual(try Data(contentsOf: storedURL), imageData)
        XCTAssertTrue(service.shouldSplitWideImage(imageUrl: storedURL))
    }

    func testStorePageImageStoresSmallPNGWithoutTranscoding() throws {
        let sourceURL = tempDirectory.appendingPathComponent("source.png")
        let service = ImageService.shared
        let imageData = makeTransparentPNGData()

        try imageData.write(to: sourceURL, options: .atomic)

        XCTAssertNotNil(
            service.storePageImage(
                imageUrl: sourceURL,
                destinationUrl: tempDirectory,
                pageNumber: "2"
            )
        )

        let storedURL = try XCTUnwrap(service.storedImagePath(folderUrl: tempDirectory, pageNumber: "2"))
        XCTAssertEqual(storedURL.pathExtension, "png")
        XCTAssertEqual(try Data(contentsOf: storedURL), imageData)
    }

    func testStorePageImageStoresSmallHEICWithoutTranscoding() throws {
        let sourceURL = tempDirectory.appendingPathComponent("source.heic")
        let service = ImageService.shared
        let imageData = try makeHEICData()

        try imageData.write(to: sourceURL, options: .atomic)

        XCTAssertNotNil(
            service.storePageImage(
                imageUrl: sourceURL,
                destinationUrl: tempDirectory,
                pageNumber: "7"
            )
        )

        let storedURL = try XCTUnwrap(service.storedImagePath(folderUrl: tempDirectory, pageNumber: "7"))
        XCTAssertEqual(storedURL.pathExtension, "heic")
        XCTAssertEqual(try Data(contentsOf: storedURL), imageData)
    }

    func testStorePageImageDownsamplesLargeOpaqueImageToJPEG() throws {
        let sourceURL = tempDirectory.appendingPathComponent("large.jpg")
        let service = ImageService.shared
        let imageData = makeJPEGData(
            color: .systemOrange,
            size: CGSize(width: 5_000, height: 100)
        )

        try imageData.write(to: sourceURL, options: .atomic)

        XCTAssertNotNil(
            service.storePageImage(
                imageUrl: sourceURL,
                destinationUrl: tempDirectory,
                pageNumber: "3"
            )
        )

        let storedURL = try XCTUnwrap(service.storedImagePath(folderUrl: tempDirectory, pageNumber: "3"))
        let storedData = try Data(contentsOf: storedURL)
        let storedSize = try XCTUnwrap(imagePixelSize(at: storedURL))

        XCTAssertEqual(storedURL.pathExtension, "jpg")
        XCTAssertTrue(storedData.starts(with: [0xFF, 0xD8]))
        XCTAssertLessThanOrEqual(max(storedSize.width, storedSize.height), 4_096)
        XCTAssertNotEqual(storedData, imageData)
    }

    func testStorePageImageDownsamplesLargeTransparentImageToPNG() throws {
        let sourceURL = tempDirectory.appendingPathComponent("large.png")
        let service = ImageService.shared
        let imageData = makeTransparentPNGData(size: CGSize(width: 5_000, height: 100))

        try imageData.write(to: sourceURL, options: .atomic)

        XCTAssertNotNil(
            service.storePageImage(
                imageUrl: sourceURL,
                destinationUrl: tempDirectory,
                pageNumber: "4"
            )
        )

        let storedURL = try XCTUnwrap(service.storedImagePath(folderUrl: tempDirectory, pageNumber: "4"))
        let storedSize = try XCTUnwrap(imagePixelSize(at: storedURL))

        XCTAssertEqual(storedURL.pathExtension, "png")
        XCTAssertEqual(imageType(at: storedURL), .png)
        XCTAssertTrue(imageHasAlpha(at: storedURL))
        XCTAssertLessThanOrEqual(max(storedSize.width, storedSize.height), 4_096)
    }

    func testStorePageImageStoresAnimatedImageWithoutTranscoding() throws {
        let sourceURL = tempDirectory.appendingPathComponent("animated.gif")
        let service = ImageService.shared
        let imageData = makeAnimatedGIFData()

        try imageData.write(to: sourceURL, options: .atomic)

        XCTAssertTrue(service.isAnimatedImage(imageUrl: sourceURL))
        XCTAssertNotNil(
            service.storePageImage(
                imageUrl: sourceURL,
                destinationUrl: tempDirectory,
                pageNumber: "5"
            )
        )

        let storedURL = try XCTUnwrap(service.storedImagePath(folderUrl: tempDirectory, pageNumber: "5"))
        XCTAssertEqual(storedURL.pathExtension, "gif")
        XCTAssertEqual(try Data(contentsOf: storedURL), imageData)
        XCTAssertFalse(service.shouldSplitWideImage(imageUrl: storedURL))
    }

    func testStorePageImageWriteFailureDoesNotRemoveExistingCachedPage() throws {
        let cacheFolder = tempDirectory.appendingPathComponent("readonly", isDirectory: true)
        let sourceURL = tempDirectory.appendingPathComponent("large.jpg")
        let existingURL = cacheFolder.appendingPathComponent("6.jpg")
        let service = ImageService.shared
        let existingData = makeJPEGData(color: .systemBlue)
        let imageData = makeJPEGData(
            color: .systemRed,
            size: CGSize(width: 5_000, height: 100)
        )

        try FileManager.default.createDirectory(
            at: cacheFolder,
            withIntermediateDirectories: true,
            attributes: nil
        )
        try existingData.write(to: existingURL, options: .atomic)
        try imageData.write(to: sourceURL, options: .atomic)

        _ = chmod(cacheFolder.path(percentEncoded: false), S_IRUSR | S_IXUSR)
        _ = chmod(existingURL.path(percentEncoded: false), S_IRUSR)
        defer {
            _ = chmod(existingURL.path(percentEncoded: false), S_IRUSR | S_IWUSR)
            _ = chmod(cacheFolder.path(percentEncoded: false), S_IRWXU)
        }

        try XCTSkipIf(
            FileManager.default.isWritableFile(atPath: existingURL.path(percentEncoded: false)),
            "filesystem ignores read-only file permissions"
        )

        XCTAssertNil(
            service.storePageImage(
                imageUrl: sourceURL,
                destinationUrl: cacheFolder,
                pageNumber: "6"
            )
        )
        XCTAssertEqual(try Data(contentsOf: existingURL), existingData)
    }
}

private func makeJPEGData(
    color: UIColor,
    size: CGSize = CGSize(width: 120, height: 180)
) -> Data {
    let format = UIGraphicsImageRendererFormat.default()
    format.opaque = true
    format.scale = 1

    let renderer = UIGraphicsImageRenderer(size: size, format: format)
    let image = renderer.image { context in
        color.setFill()
        context.fill(CGRect(origin: .zero, size: size))
    }
    return image.jpegData(compressionQuality: 0.9)!
}

private func makeTransparentPNGData(
    size: CGSize = CGSize(width: 200, height: 100)
) -> Data {
    let format = UIGraphicsImageRendererFormat.default()
    format.opaque = false
    format.scale = 1

    let renderer = UIGraphicsImageRenderer(size: size, format: format)
    let image = renderer.image { context in
        UIColor.clear.setFill()
        context.fill(CGRect(origin: .zero, size: size))

        UIColor.systemBlue.setFill()
        context.fill(
            CGRect(
                x: size.width * 0.1,
                y: size.height * 0.2,
                width: size.width * 0.8,
                height: size.height * 0.6
            )
        )
    }
    return image.pngData()!
}

private func centerPixel(of image: UIImage) -> (red: UInt8, blue: UInt8)? {
    guard let cgImage = image.cgImage else { return nil }
    var pixel = [UInt8](repeating: 0, count: 4)
    guard let context = CGContext(
        data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }
    let center = CGPoint(x: cgImage.width / 2, y: cgImage.height / 2)
    let bounds = CGRect(x: -center.x, y: -center.y, width: CGFloat(cgImage.width), height: CGFloat(cgImage.height))
    context.draw(cgImage, in: bounds)
    return (pixel[0], pixel[2])
}

private func makeWidePNGData() -> Data {
    let format = UIGraphicsImageRendererFormat.default()
    format.opaque = true
    format.scale = 1

    let renderer = UIGraphicsImageRenderer(size: CGSize(width: 120, height: 60), format: format)
    let image = renderer.image { context in
        UIColor.systemRed.setFill()
        context.fill(CGRect(x: 0, y: 0, width: 60, height: 60))

        UIColor.systemBlue.setFill()
        context.fill(CGRect(x: 60, y: 0, width: 60, height: 60))
    }
    return image.pngData()!
}

private func makeAnimatedGIFData() -> Data {
    let data = NSMutableData()
    let frameProperties = [
        kCGImagePropertyGIFDictionary: [
            kCGImagePropertyGIFDelayTime: 0.1
        ]
    ] as CFDictionary

    let destination = CGImageDestinationCreateWithData(
        data,
        UTType.gif.identifier as CFString,
        2,
        nil
    )!
    CGImageDestinationAddImage(
        destination,
        makeCGImage(color: .systemRed),
        frameProperties
    )
    CGImageDestinationAddImage(
        destination,
        makeCGImage(color: .systemGreen),
        frameProperties
    )
    _ = CGImageDestinationFinalize(destination)

    return data as Data
}

private func makeHEICData() throws -> Data {
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(
        data,
        UTType.heic.identifier as CFString,
        1,
        nil
    ) else {
        throw XCTSkip("HEIC encoding is unavailable in this test environment")
    }

    let options = [
        kCGImageDestinationLossyCompressionQuality: 0.9
    ] as CFDictionary
    CGImageDestinationAddImage(destination, makeCGImage(color: .systemPurple), options)

    guard CGImageDestinationFinalize(destination) else {
        throw XCTSkip("HEIC encoding failed in this test environment")
    }
    return data as Data
}

private func makeCGImage(
    color: UIColor,
    size: CGSize = CGSize(width: 32, height: 32)
) -> CGImage {
    let format = UIGraphicsImageRendererFormat.default()
    format.opaque = true
    format.scale = 1

    let renderer = UIGraphicsImageRenderer(size: size, format: format)
    let image = renderer.image { context in
        color.setFill()
        context.fill(CGRect(origin: .zero, size: size))
    }
    return image.cgImage!
}

private func imagePixelSize(at url: URL) -> CGSize? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
          let height = properties[kCGImagePropertyPixelHeight] as? NSNumber else {
        return nil
    }

    return CGSize(width: width.doubleValue, height: height.doubleValue)
}

private func imageType(at url: URL) -> UTType? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let typeIdentifier = CGImageSourceGetType(source) else {
        return nil
    }
    return UTType(typeIdentifier as String)
}

private func imageHasAlpha(at url: URL) -> Bool {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
        return false
    }

    switch image.alphaInfo {
    case .alphaOnly, .first, .last, .premultipliedFirst, .premultipliedLast:
        return true
    case .none, .noneSkipFirst, .noneSkipLast:
        return false
    @unknown default:
        return true
    }
}

private func extractTranslationConfigData(from body: Data?) -> Data? {
    guard let body,
          let nameRange = body.range(of: Data("name=\"config\"".utf8)),
          let headerEndRange = body.range(of: Data("\r\n\r\n".utf8), in: nameRange.upperBound..<body.endIndex),
          let partEndRange = body.range(of: Data("\r\n--".utf8), in: headerEndRange.upperBound..<body.endIndex) else {
        return nil
    }
    return body.subdata(in: headerEndRange.upperBound..<partEndRange.lowerBound)
}

private func extractTranslationConfigJSON(from body: Data?) -> [String: Any]? {
    extractTranslationConfigData(from: body)
        .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
}

private func makeTranslationCompletedFrame(data: Data) -> Data {
    var length = UInt32(data.count).bigEndian
    var payload = Data([0])
    payload.append(Data(bytes: &length, count: MemoryLayout<UInt32>.size))
    payload.append(data)
    return payload
}
