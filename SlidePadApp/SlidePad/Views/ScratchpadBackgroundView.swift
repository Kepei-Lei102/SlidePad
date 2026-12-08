import SwiftUI

/// High-contrast scratchpad backgrounds: Grid (arrays/truth tables), Whiteboard, Blackboard (`#151B3C`).
/// Grid & dot spacing scales proportionally to canonical `1280×720` so handwriting inside boxes
/// aligns 1:1 across iPad, 4K External HDMI, and Mac Stage!
struct ScratchpadBackgroundView: View {
    let bg: BoardBackground

    var body: some View {
        GeometryReader { _ in
            switch bg {
            case .white:
                Color(hex: "#FBFCFE")
            case .grid:
                ZStack {
                    Color(hex: "#FBFCFE")
                    Canvas { ctx, size in
                        let sx = size.width / SlidePadConstants.logicalWidth
                        let sy = size.height / SlidePadConstants.logicalHeight
                        let minorStep: CGFloat = 32 // 40 cells across 1280, 22.5 across 720
                        let majorEvery = 5

                        var minorPath = Path()
                        var majorPath = Path()

                        var col = 0
                        while CGFloat(col) * minorStep <= SlidePadConstants.logicalWidth + 0.5 {
                            let x = CGFloat(col) * minorStep * sx
                            if col % majorEvery == 0 {
                                majorPath.move(to: CGPoint(x: x, y: 0))
                                majorPath.addLine(to: CGPoint(x: x, y: size.height))
                            } else {
                                minorPath.move(to: CGPoint(x: x, y: 0))
                                minorPath.addLine(to: CGPoint(x: x, y: size.height))
                            }
                            col += 1
                        }

                        var row = 0
                        while CGFloat(row) * minorStep <= SlidePadConstants.logicalHeight + 0.5 {
                            let y = CGFloat(row) * minorStep * sy
                            if row % majorEvery == 0 {
                                majorPath.move(to: CGPoint(x: 0, y: y))
                                majorPath.addLine(to: CGPoint(x: size.width, y: y))
                            } else {
                                minorPath.move(to: CGPoint(x: 0, y: y))
                                minorPath.addLine(to: CGPoint(x: size.width, y: y))
                            }
                            row += 1
                        }

                        ctx.stroke(minorPath, with: .color(Color(hex: "#151B3C").opacity(0.085)), lineWidth: max(0.75, 1.0 * sx))
                        ctx.stroke(majorPath, with: .color(Color(hex: "#151B3C").opacity(0.18)), lineWidth: max(1.0, 1.3 * sx))
                    }
                }
            case .dark:
                ZStack {
                    Color(hex: "#151B3C")
                    Canvas { ctx, size in
                        let sx = size.width / SlidePadConstants.logicalWidth
                        let sy = size.height / SlidePadConstants.logicalHeight
                        let logicalStep: CGFloat = 36
                        let dotR = max(0.9, 1.25 * sx)

                        var ly: CGFloat = logicalStep / 2
                        while ly < SlidePadConstants.logicalHeight {
                            var lx: CGFloat = logicalStep / 2
                            while lx < SlidePadConstants.logicalWidth {
                                let x = lx * sx
                                let y = ly * sy
                                ctx.fill(
                                    Path(ellipseIn: CGRect(x: x - dotR, y: y - dotR, width: dotR * 2, height: dotR * 2)),
                                    with: .color(.white.opacity(0.15))
                                )
                                lx += logicalStep
                            }
                            ly += logicalStep
                        }
                    }
                }
            }
        }
    }
}
