import Foundation

struct PhotoGridLayout {
    static let padding: CGFloat = 16
    static let spacing: CGFloat = 12
    static let cellPadding: CGFloat = 5

    let columns: Int
    let thumbnailSize: CGFloat

    init(width: CGFloat, targetSize: CGFloat) {
        let available = max(0, width - Self.padding * 2)
        let targetCell = max(1, targetSize) + Self.cellPadding * 2
        columns = max(1, Int((available + Self.spacing) / (targetCell + Self.spacing)))
        let cellWidth = max(0, (available - CGFloat(columns - 1) * Self.spacing) / CGFloat(columns))
        thumbnailSize = max(0, cellWidth - Self.cellPadding * 2)
    }

    /// Reuse decoded images across small window resizes instead of decoding every pixel step.
    func pixelSize(displayScale: CGFloat) -> Int {
        max(128, Int(ceil(thumbnailSize * displayScale / 128)) * 128)
    }
}
