import CoreImage.CIFilterBuiltins
import SwiftUI

/// A QR code with soft corners. CoreImage makes the pattern, and this only draws it.
struct QRCode: View {
    private let grid: Grid

    struct Grid: Equatable {
        var side: Int
        var dark: [Bool]
        func isDark(_ x: Int, _ y: Int) -> Bool {
            x >= 0 && y >= 0 && x < side && y < side && dark[y * side + x]
        }
    }

    init?(_ link: URL) {
        guard let grid = Self.grid(for: link) else { return nil }
        self.grid = grid
    }

    static func grid(for link: URL) -> Grid? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(link.absoluteString.utf8)
        filter.correctionLevel = "M"
        guard let image = filter.outputImage else { return nil }
        let side = Int(image.extent.width)
        guard side > 0 else { return nil }
        // Four bytes for each dot. With one, macOS 15 fills in nothing and the whole code would be black.
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        CIContext(options: [.useSoftwareRenderer: true, .workingColorSpace: NSNull()])
            .render(image, toBitmap: &pixels, rowBytes: side * 4, bounds: image.extent, format: .RGBA8, colorSpace: nil)
        return Grid(side: side, dark: (0..<side * side).map { pixels[$0 * 4] < 128 })
    }

    var body: some View {
        Canvas { context, size in
            context.fill(path(in: .init(origin: .zero, size: size)), with: .color(.black))
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityElement()
        .accessibilityLabel("QR code for your iPhone")
    }

    /// Fills `rect` with the code. Only corners with no dark neighbour are rounded, so it stays easy to scan.
    nonisolated func path(in rect: CGRect) -> Path {
        let unit = rect.width / Double(grid.side)
        var path = Path()
        for y in 0..<grid.side {
            for x in 0..<grid.side where grid.isDark(x, y) {
                let up = grid.isDark(x, y - 1), down = grid.isDark(x, y + 1)
                let left = grid.isDark(x - 1, y), right = grid.isDark(x + 1, y)
                let r = unit * 0.45
                path.addRoundedRect(
                    in: CGRect(x: rect.minX + Double(x) * unit, y: rect.minY + Double(y) * unit, width: unit + 0.2, height: unit + 0.2),
                    cornerRadii: .init(topLeading: up || left ? 0 : r, bottomLeading: down || left ? 0 : r,
                                       bottomTrailing: down || right ? 0 : r, topTrailing: up || right ? 0 : r))
            }
        }
        return path
    }
}
