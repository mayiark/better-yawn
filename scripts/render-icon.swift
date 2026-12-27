import ImageIO
import SwiftUI

// Draws the app icon and the pictures in design/logo. The pillow in Yawn's windows is in Sources/YawnUI/Artwork.swift.
//   swift render-icon.swift <folder.iconset>       the app icon, ready for iconutil
//   swift render-icon.swift --pictures <folder>    the same drawing for GitHub and a website

struct Failure: Error, CustomStringConvertible { let description: String }

// The drawing, in a square of 512 by 512 with y pointing down.
let pillow = "M265.6 134.3C273 134.2 288.6 133.8 294.4 137.9C298.3 140.7 305.3 152.5 308.3 157.2C318.6 173.1 312.7 177.5 310.5 194.7C307 222 329 242.2 356.3 236.5C372.7 233.1 377.4 227.5 393.1 236.2C407 243.9 418.3 250.8 435.1 244.6C447.6 240 457.2 225.3 461.6 256.9C466.7 292.5 448.8 313.4 457.6 339.9C461.9 353 472.8 365.1 462.4 379.4C452.5 393 437 387.5 422.2 388.3C393.6 389.8 360.3 407.4 332.7 417.3C278.6 436.6 239.6 436.6 183.7 428.5C154.8 424.3 133.3 420.2 104.7 429.2C93.9 432.6 83.3 434.3 74.6 424.6C59.4 407.5 80.5 393.5 67.6 362.3C60.1 344.3 52.6 335.3 48.9 314.3C42 275.4 62.5 254.9 51.6 225.8C47.1 213.8 37.7 202.1 47.6 188.6C57.6 175 73 180.5 87.8 179.7C116.5 178.2 150 160.4 177.8 150.5C206.8 140.2 234.7 134.6 265.6 134.3Z"
let star = "M389.3 81.6C393.5 76.3 401.2 75.3 406.6 79.5C408.1 80.7 409.3 82.2 410.1 84L418.8 103.8C422.6 112.4 429.8 119.2 438.7 122.4L459 129.7C465.3 132.1 468.5 139.2 466.2 145.5C465.5 147.3 464.4 149 463 150.3L446.9 164.7C439.9 170.9 435.7 179.8 435.4 189.2L434.7 210.9C434.3 217.7 428.6 222.9 421.8 222.6C419.9 222.5 418.1 222 416.5 221.1L397.8 210.2C389.6 205.4 379.8 204.3 370.7 206.9L349.9 212.8C343.4 214.6 336.6 210.8 334.8 204.3C334.3 202.4 334.2 200.5 334.6 198.7L339.3 177.6C341.3 168.3 339.3 158.6 333.9 150.7L321.8 132.8C318.1 127.1 319.7 119.5 325.4 115.8C327 114.8 328.7 114.2 330.6 113.9L352.1 111.6C361.5 110.7 370.2 106 376.1 98.6Z"
let eyes = "M124.8 334.1C142.1 360.5 177.5 367.9 203.9 350.6C214.4 343.7 222.4 333.5 226.5 321.6C229.8 311.8 224.6 301.2 214.8 297.9C205 294.6 194.4 299.8 191.1 309.6C187.6 319.8 176.4 325.2 166.2 321.6C162.1 320.2 158.5 317.5 156.2 313.8C150.6 305.2 139 302.7 130.3 308.3C121.7 313.9 119.2 325.4 124.8 334.1ZM259.5 317.6C276.8 344 312.2 351.4 338.6 334.1C349.1 327.2 357.1 317 361.3 305.1C364.6 295.3 359.3 284.7 349.6 281.4C339.8 278 329.2 283.3 325.9 293.1C322.3 303.3 311.1 308.7 300.9 305.1C296.8 303.7 293.3 300.9 290.9 297.3C285.3 288.6 273.8 286.1 265.1 291.8C256.4 297.4 253.9 308.9 259.5 317.6Z"

/// Where the drawing sits in its black square: how large, and how far above the middle.
struct Place { var scale: CGFloat; var up: CGFloat }
let icon = Place(scale: 0.88, up: 10)    // about as large as the drawings in other app icons
let logo = Place(scale: 1.05, up: 12)
let round = Place(scale: 0.86, up: 10)   // still whole when a website cuts the square into a circle

/// Tiny icons get simpler eyes on whole pixels, and a wider gap around the star. All in pixels of the black square.
struct Tiny { var side: CGFloat; var left, right: CGPoint; var half, deep, line, gap: CGFloat }
let tinyIcon = Tiny(side: 28, left: CGPoint(x: 10, y: 17), right: CGPoint(x: 16, y: 17), half: 1.5, deep: 1.5, line: 2, gap: 0.6)
let tinyLogo = Tiny(side: 28, left: CGPoint(x: 9, y: 17), right: CGPoint(x: 17, y: 17), half: 2, deep: 2, line: 2, gap: 0.6)

struct Shape { var path: CGPath; var colour: String; var line: CGFloat?; var name: String }

func path(_ text: String) -> CGPath {
    let path = CGMutablePath()
    var pieces: [String] = []
    for letter in text { if letter.isLetter { pieces.append("") }; pieces[pieces.count - 1].append(letter) }
    for piece in pieces {
        let n = piece.dropFirst().split(separator: " ").map { Double($0)! }
        let points = stride(from: 0, to: n.count, by: 2).map { CGPoint(x: n[$0], y: n[$0 + 1]) }
        switch piece.first {
        case "M": path.move(to: points[0])
        case "L": path.addLine(to: points[0])
        case "C": path.addCurve(to: points[2], control1: points[0], control2: points[1])
        default: path.closeSubpath()
        }
    }
    return path
}

/// The parts in the order they are painted, in a 512 square.
func shapes(_ place: Place, tiny: Tiny? = nil) -> [Shape] {
    var move = CGAffineTransform(translationX: 256, y: 256 - place.up).scaledBy(x: place.scale, y: place.scale)
        .translatedBy(x: -255, y: -255.4)
    func placed(_ text: String) -> CGPath { path(text).copy(using: &move)! }
    var list = [Shape(path: placed(pillow), colour: "#fff", name: "pillow")]
    if let tiny {
        let pixel = 512 / tiny.side
        list.append(Shape(path: placed(star), colour: "#000", line: 2 * (24.8 * place.scale + tiny.gap * pixel), name: "gap"))
        let arcs = CGMutablePath()
        for eye in [tiny.left, tiny.right] {
            arcs.move(to: CGPoint(x: (eye.x - tiny.half) * pixel, y: eye.y * pixel))
            arcs.addQuadCurve(to: CGPoint(x: (eye.x + tiny.half) * pixel, y: eye.y * pixel),
                              control: CGPoint(x: eye.x * pixel, y: (eye.y + 2 * tiny.deep) * pixel))
        }
        list.append(Shape(path: arcs, colour: "#000", line: tiny.line * pixel, name: "eyes"))
    } else {
        list.append(Shape(path: placed(eyes), colour: "#000", name: "eyes"))
    }
    list.append(Shape(path: placed(star), colour: "#ffdf6b", name: "star"))
    return list
}

/// Apple's rounded Mac shape: corners of 185.4 on a side of 824.
func tile(_ square: CGRect) -> CGPath {
    RoundedRectangle(cornerRadius: square.width * 185.4 / 824, style: .continuous).path(in: square).cgPath
}

func colour(_ hex: String) -> CGColor {
    var digits = hex.dropFirst().map { Int(String($0), radix: 16)! }
    if digits.count == 3 { digits = digits.flatMap { [$0, $0] } }
    func part(_ i: Int) -> CGFloat { CGFloat(digits[i] * 16 + digits[i + 1]) / 255 }
    return CGColor(srgbRed: part(0), green: part(2), blue: part(4), alpha: 1)
}

func image(side: Int, margin: CGFloat, rounded: Bool, _ list: [Shape]) -> CGImage {
    let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.translateBy(x: 0, y: CGFloat(side))
    context.scaleBy(x: 1, y: -1)
    let square = CGRect(x: 0, y: 0, width: side, height: side).insetBy(dx: margin, dy: margin)
    context.addPath(rounded ? tile(square) : CGPath(rect: square, transform: nil))
    context.clip()
    context.setFillColor(colour("#000"))
    context.fill(square)
    context.translateBy(x: margin, y: margin)
    context.scaleBy(x: square.width / 512, y: square.width / 512)
    context.setLineCap(.round)
    context.setLineJoin(.round)
    for shape in list {
        context.addPath(shape.path)
        if let line = shape.line {
            context.setStrokeColor(colour(shape.colour))
            context.setLineWidth(line)
            context.strokePath()
        } else {
            context.setFillColor(colour(shape.colour))
            context.fillPath()
        }
    }
    return context.makeImage()!
}

func svg(_ list: [Shape], rounded: Bool) -> String {
    func text(_ path: CGPath) -> String {
        var text = ""
        func add(_ letter: String, _ points: CGPoint...) {
            text += letter + points.flatMap { [$0.x, $0.y] }.map { value in
                let number = (value * 10).rounded() / 10
                return number == number.rounded() ? "\(Int(number))" : "\(number)"
            }.joined(separator: " ")
        }
        path.applyWithBlock { element in
            let p = element.pointee.points
            switch element.pointee.type {
            case .moveToPoint: add("M", p[0])
            case .addLineToPoint: add("L", p[0])
            case .addQuadCurveToPoint: add("Q", p[0], p[1])
            case .addCurveToPoint: add("C", p[0], p[1], p[2])
            default: add("Z")
            }
        }
        return text
    }
    let square = CGRect(x: 0, y: 0, width: 512, height: 512)
    var lines = [#"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512">"#, "<title>Yawn</title>",
                 ##"<path fill="#000" d="\##(text(rounded ? tile(square) : CGPath(rect: square, transform: nil)))"/>"##]
    for shape in list {
        let paint = shape.line.map {
            #"fill="none" stroke="\#(shape.colour)" stroke-width="\#(($0 * 10).rounded() / 10)" stroke-linecap="round" stroke-linejoin="round""#
        } ?? #"fill="\#(shape.colour)""#
        lines.append(#"<path id="\#(shape.name)" \#(paint) d="\#(text(shape.path))"/>"#)
    }
    return (lines + ["</svg>", ""]).joined(separator: "\n")
}

func write(_ image: CGImage, _ url: URL) throws {
    guard let target = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
        throw Failure(description: "Could not write \(url.lastPathComponent).")
    }
    CGImageDestinationAddImage(target, image, nil)
    guard CGImageDestinationFinalize(target) else {
        throw Failure(description: "Could not write \(url.lastPathComponent).")
    }
}

// Apple's grid is an 824 square in the middle of 1024. The two smallest are a little larger and sit on whole pixels.
// There are no plain 16 and 32 pixel files: macOS 26 and later would shrink the icon into a grey frame if it found them,
// and every macOS makes those sizes from the @2x files instead.
let files: [(name: String, side: Int, margin: CGFloat)] = [
    ("16x16@2x", 32, 2), ("32x32@2x", 64, 6), ("128x128", 128, 12), ("128x128@2x", 256, 25),
    ("256x256", 256, 25), ("256x256@2x", 512, 50), ("512x512", 512, 50), ("512x512@2x", 1024, 100),
]

do {
    let words = Array(CommandLine.arguments.dropFirst())
    guard let last = words.last, words.count == 1 || (words.count == 2 && words[0] == "--pictures"), !last.hasPrefix("-") else {
        throw Failure(description: "usage: render-icon.swift <folder.iconset>, or --pictures <folder>")
    }
    let folder = URL(fileURLWithPath: last, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    if words.count == 1 {
        for file in files {
            let list = shapes(icon, tiny: file.side == 32 ? tinyIcon : nil)
            try write(image(side: file.side, margin: file.margin, rounded: true, list), folder.appending(path: "icon_\(file.name).png"))
        }
    } else {
        let tab = shapes(logo, tiny: tinyLogo)
        try svg(shapes(logo), rounded: false).write(to: folder.appending(path: "yawn.svg"), atomically: true, encoding: .utf8)
        try write(image(side: 512, margin: 0, rounded: false, shapes(round)), folder.appending(path: "github-512.png"))
        try svg(tab, rounded: true).write(to: folder.appending(path: "website-tab.svg"), atomically: true, encoding: .utf8)
        try write(image(side: 32, margin: 0, rounded: true, tab), folder.appending(path: "website-tab-32.png"))
    }
} catch {
    FileHandle.standardError.write(Data("render-icon: \(error)\n".utf8))
    exit(1)
}
