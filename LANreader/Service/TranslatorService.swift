import Foundation
import UIKit
import Alamofire
import Logging
import Dependencies

actor TranslatorService {
    private static let logger = Logger(label: "TranslatorService")

    static let shared = TranslatorService()

    private var session: Session
    private let snakeCaseEncoder: JSONEncoder

    init() {
        self.session = Session()
        self.snakeCaseEncoder = JSONEncoder()
        self.snakeCaseEncoder.keyEncodingStrategy = .convertToSnakeCase
    }

    func translatePage(
        original: URL,
        settings: TranslationSettings
    ) -> AsyncThrowingStream<TranslationStatus, Error>? {
        let urlString = settings.url.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !urlString.isEmpty,
              let data = UIImage(
                  contentsOfFile: original.path(percentEncoded: false)
              )?.jpegData(compressionQuality: 0.8),
              let url = URL(string: "\(urlString)/translate/with-form/image/stream") else {
            Self.logger.error("Failed to get image data or create URL.")
            return nil
        }

        let config = settings.toTranslatorConfig()

        let multipartFormData = MultipartFormData()
        multipartFormData.append(data, withName: "image", fileName: "image.jpeg", mimeType: "image/jpeg")
        if let configData = try? self.snakeCaseEncoder.encode(config) {
            multipartFormData.append(configData, withName: "config", mimeType: "application/json")
        }

        do {
            var request = try URLRequest(url: url, method: .post)
            request.httpBody = try multipartFormData.encode()
            request.setValue(multipartFormData.contentType, forHTTPHeaderField: "Content-Type")

            let streamRequest = session.streamRequest(request).validate()
            return TranslationStreamHandler().processStreamResponse(streamRequest)
        } catch {
            Self.logger.error("Failed to create multipart request: \(error)")
            return nil
        }
    }
}

extension TranslatorService: DependencyKey {
    static let liveValue = TranslatorService.shared
    static let testValue = TranslatorService.shared
}

extension DependencyValues {
  var translatorService: TranslatorService {
    get { self[TranslatorService.self] }
    set { self[TranslatorService.self] = newValue }
  }
}
