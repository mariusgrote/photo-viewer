import Foundation

/// Rotates photos on disk for one browser tab and refreshes that tab afterwards.
@MainActor
final class PhotoRotationController: ObservableObject {
    @Published private(set) var rotatingURL: URL?
    @Published private(set) var support: (url: URL, status: PhotoRotationSupport)?
    @Published var errorMessage: String?

    private let rotate: @Sendable (URL, RotationDirection) throws -> Int
    private let checkSupport: @Sendable (URL) -> PhotoRotationSupport
    private var supportRevision = 0

    init(rotate: @escaping @Sendable (URL, RotationDirection) throws -> Int = { try PhotoRotation.rotate(at: $0, $1) },
         checkSupport: @escaping @Sendable (URL) -> PhotoRotationSupport = { PhotoRotation.support(at: $0) }) {
        self.rotate = rotate
        self.checkSupport = checkSupport
    }

    var isRotating: Bool { rotatingURL != nil }

    func status(for url: URL?) -> PhotoRotationSupport? {
        guard let url, support?.url == url else { return nil }
        return support?.status
    }

    func canRotate(_ url: URL?) -> Bool {
        !isRotating && status(for: url) == .supported
    }

    /// Checks off the main thread whether the photo can be rotated losslessly.
    func evaluate(_ url: URL?) async {
        supportRevision += 1
        let revision = supportRevision
        guard let url else {
            support = nil
            return
        }
        if support?.url != url { support = nil }
        let checkSupport = checkSupport
        let status = await Task.detached(priority: .utility) { checkSupport(url) }.value
        if revision == supportRevision { support = (url, status) }
    }

    /// Rotates `url` 90° in `direction`. The model may move to another photo or folder meanwhile;
    /// only views and caches that still show this file are refreshed.
    func rotate(_ url: URL, _ direction: RotationDirection, in model: BrowserModel) async {
        guard !isRotating else { return }
        rotatingURL = url
        let rotate = rotate
        let (result, signature) = await Task.detached(priority: .userInitiated) {
            (Result { try rotate(url, direction) }, FileSignature.read(url))
        }.value
        rotatingURL = nil
        model.imagePipeline.invalidate(url, keeping: signature)
        switch result {
        case .success:
            model.imageRevision += 1
            if model.folder?.standardizedFileURL == url.deletingLastPathComponent().standardizedFileURL {
                model.refresh()
            }
        case .failure(let error):
            errorMessage = "“\(url.lastPathComponent)” was not rotated. \(error.localizedDescription)"
            if support?.url == url { await evaluate(url) }
        }
    }
}
