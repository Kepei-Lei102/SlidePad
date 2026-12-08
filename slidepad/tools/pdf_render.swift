import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

struct PageDimension: Encodable {
    let width: Double
    let height: Double
}

struct PdfInfoPayload: Encodable {
    let pageCount: Int
    let pages: [PageDimension]
}

private func fail(_ message: String, code: Int32 = 1) -> Never {
    if let data = (message + "\n").data(using: .utf8) {
        FileHandle.standardError.write(data)
    }
    exit(code)
}

private func effectivePageSize(for page: PDFPage) -> (width: Double, height: Double) {
    let box = page.bounds(for: .cropBox)
    let rot = ((page.rotation % 360) + 360) % 360
    let swapped = (rot == 90 || rot == 270)
    let rawW = Double(swapped ? box.height : box.width)
    let rawH = Double(swapped ? box.width : box.height)
    return (max(1.0, rawW), max(1.0, rawH))
}

private func round2(_ value: Double) -> Double {
    (value * 100.0).rounded() / 100.0
}

private func runInfo(pdfPath: String) {
    let url = URL(fileURLWithPath: pdfPath)
    guard let doc = PDFDocument(url: url) else {
        fail("Failed to open PDF: \(pdfPath)")
    }

    let count = doc.pageCount
    var pages: [PageDimension] = []
    pages.reserveCapacity(count)

    for i in 0..<count {
        if let page = doc.page(at: i) {
            let eff = effectivePageSize(for: page)
            pages.append(PageDimension(width: round2(eff.width), height: round2(eff.height)))
        } else {
            pages.append(PageDimension(width: 595.0, height: 842.0))
        }
    }

    let payload = PdfInfoPayload(pageCount: count, pages: pages)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    guard let data = try? encoder.encode(payload) else {
        fail("Failed to encode PDF metadata JSON")
    }
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data("\n".utf8))
}

private func runRender(pdfPath: String, pageIndex: Int, rawMaxDim: Int, outPath: String) {
    let url = URL(fileURLWithPath: pdfPath)
    guard let doc = PDFDocument(url: url) else {
        fail("Failed to open PDF: \(pdfPath)")
    }
    guard pageIndex >= 0 && pageIndex < doc.pageCount else {
        fail("Page index out of range: \(pageIndex) (pageCount=\(doc.pageCount))")
    }
    guard let page = doc.page(at: pageIndex) else {
        fail("Unable to access page \(pageIndex)")
    }

    let maxDim = max(400, min(3200, rawMaxDim))
    let eff = effectivePageSize(for: page)
    let scale = Double(maxDim) / max(eff.width, eff.height)
    let targetW = max(1, Int((eff.width * scale).rounded()))
    let targetH = max(1, Int((eff.height * scale).rounded()))

    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
    guard let ctx = CGContext(
        data: nil,
        width: targetW,
        height: targetH,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: bitmapInfo
    ) else {
        fail("Failed to create CGContext (\(targetW)x\(targetH))")
    }

    // Solid white background matching native PDFView paper color
    ctx.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
    ctx.fill(CGRect(x: 0, y: 0, width: targetW, height: targetH))

    ctx.interpolationQuality = .high
    ctx.setShouldAntialias(true)
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldSmoothFonts(true)

    ctx.saveGState()
    ctx.scaleBy(x: CGFloat(targetW) / CGFloat(eff.width), y: CGFloat(targetH) / CGFloat(eff.height))
    page.draw(with: .cropBox, to: ctx)
    ctx.restoreGState()

    guard let cgImage = ctx.makeImage() else {
        fail("Failed to produce CGImage for page \(pageIndex)")
    }

    let outURL = URL(fileURLWithPath: outPath)
    guard let dest = CGImageDestinationCreateWithURL(
        outURL as CFURL,
        UTType.png.identifier as CFString,
        1,
        nil
    ) else {
        fail("Failed to create PNG destination: \(outPath)")
    }
    CGImageDestinationAddImage(dest, cgImage, nil)
    guard CGImageDestinationFinalize(dest) else {
        fail("Failed to finalize PNG output: \(outPath)")
    }
}

let args = CommandLine.arguments
guard args.count >= 3 else {
    fail("Usage: slidepad-pdf-render info <pdf_path> | render <pdf_path> <page_index> <max_dim_px> <out_png_path>", code: 2)
}

switch args[1] {
case "info":
    guard args.count == 3 else {
        fail("Usage: slidepad-pdf-render info <pdf_path>", code: 2)
    }
    runInfo(pdfPath: args[2])

case "render":
    guard args.count == 6,
          let pageIndex = Int(args[3]),
          let maxDim = Int(args[4]) else {
        fail("Usage: slidepad-pdf-render render <pdf_path> <page_index> <max_dim_px> <out_png_path>", code: 2)
    }
    runRender(pdfPath: args[2], pageIndex: pageIndex, rawMaxDim: maxDim, outPath: args[5])

default:
    fail("Unknown subcommand: \(args[1])", code: 2)
}
