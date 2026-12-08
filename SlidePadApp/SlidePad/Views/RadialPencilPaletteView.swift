import SwiftUI
import UIKit

/// Apple Pencil Pro Squeeze Hover Radial Palette (`236×236pt` frosted studio glass ring):
/// - Framed strictly to `236×236pt` (zero full-stage backdrop!) so the very first Pencil stroke
///   outside the disc draws immediately while `StageHoverMonitorView` dismisses the ring!
/// - Center button: Close (`✕`) with subtle whiteboard status indicator
/// - Inner ring (5 buttons at 72°, `r=50pt`, `42×42pt` targets): 钢笔, 荧光笔, 橡皮, 激光, 撤销 (stays open on Undo!)
/// - Outer ring (6 ink color dots at 60°, `r=93pt`, `42×42pt` targets, `26pt` dots): SlidePad brand ink palette
/// NEVER mounted on `ExternalStageView` — strictly iPad presenter UI!
struct RadialPencilPaletteView: View {
    @ObservedObject var store: PresentationStore

    static let paletteDiameter: CGFloat = 236
    private let diameter: CGFloat = RadialPencilPaletteView.paletteDiameter
    private let innerRingRadius: CGFloat = 50
    private let outerRingRadius: CGFloat = 93

    /// Clamps the radial palette center strictly inside the stage while respecting top/bottom HUD safe insets.
    static func clampedCenter(for rawAnchor: CGPoint, in stageSize: CGSize) -> CGPoint {
        let anchor = (rawAnchor == .zero)
            ? CGPoint(x: stageSize.width * 0.5, y: stageSize.height * 0.5)
            : rawAnchor
        let half = paletteDiameter * 0.5
        let horizontalInset: CGFloat = 14
        let topSafeInset: CGFloat = 26
        let bottomSafeInset: CGFloat = 26
        let minX = min(stageSize.width * 0.5, half + horizontalInset)
        let maxX = max(minX, stageSize.width - half - horizontalInset)
        let minY = min(stageSize.height * 0.5, half + topSafeInset)
        let maxY = max(minY, stageSize.height - half - bottomSafeInset)
        return CGPoint(
            x: min(max(anchor.x, minX), maxX),
            y: min(max(anchor.y, minY), maxY)
        )
    }

    private struct RadialToolItem: Identifiable {
        let id: String
        let label: String
        let systemImage: String
        let accent: Color
        let isActive: Bool
        let isEnabled: Bool
        let isLightForegroundOnActive: Bool
        let dismissOnTap: Bool
        let action: () -> Void
    }

    var body: some View {
        radialRingBody
            .frame(width: diameter, height: diameter)
            .contentShape(Circle())
            .environment(\.colorScheme, .dark)
    }

    private var radialRingBody: some View {
        let tools = buildToolItems()
        let colors = InkColorPreset.presets

        return ZStack {
            // Outer dark frosted studio glass disc with high-contrast rim for dark #151B3C blackboard visibility
            Circle()
                .fill(.ultraThinMaterial)
                .overlay(
                    Circle()
                        .fill(Color(hex: "#151B3C").opacity(0.86))
                )
                .overlay(
                    Circle()
                        .stroke(
                            LinearGradient(
                                colors: [Color.white.opacity(0.42), Color(hex: "#5EEAD4").opacity(0.45)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 1.4
                        )
                )
                .shadow(color: Color.black.opacity(0.52), radius: 24, y: 10)
                .frame(width: diameter, height: diameter)

            // Subtle divider ring separating inner tool ring & outer color ring
            Circle()
                .stroke(Color.white.opacity(0.13), lineWidth: 1)
                .frame(width: 144, height: 144)
                .allowsHitTesting(false)

            // Outer Ring: 6 Ink Color Dots (60° intervals starting at -90°)
            ForEach(Array(colors.enumerated()), id: \.element.id) { idx, preset in
                let angle = (-CGFloat.pi / 2) + (CGFloat(idx) * (2 * .pi / CGFloat(max(1, colors.count))))
                let dx = cos(angle) * outerRingRadius
                let dy = sin(angle) * outerRingRadius
                let isSelected = (store.selectedColor == preset)

                Button {
                    triggerLightHaptic()
                    store.selectedColor = preset
                    store.restoreDrawingToolIfNeeded()
                    store.dismissRadialPalette()
                } label: {
                    ZStack {
                        Circle()
                            .fill(Color(uiColor: preset.uiColor))
                            .frame(width: 26, height: 26)
                            .overlay(
                                Circle()
                                    .stroke(
                                        preset.isDark ? Color(hex: "#CBD5E1").opacity(0.92) : Color.white.opacity(0.45),
                                        lineWidth: preset.isDark ? 1.8 : 1.0
                                    )
                            )
                        if isSelected {
                            Circle()
                                .stroke(Color(hex: "#5EEAD4"), lineWidth: 2.6)
                                .frame(width: 33, height: 33)
                                .shadow(color: Color(hex: "#17B3A3").opacity(0.70), radius: 5)
                        }
                    }
                    .frame(width: 42, height: 42)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(preset.name)
                .offset(x: dx, y: dy)
            }

            // Inner Ring: 5 Tool Buttons (72° intervals starting at -90°)
            ForEach(Array(tools.enumerated()), id: \.element.id) { idx, item in
                let angle = (-CGFloat.pi / 2) + (CGFloat(idx) * (2 * .pi / CGFloat(tools.count)))
                let dx = cos(angle) * innerRingRadius
                let dy = sin(angle) * innerRingRadius

                Button {
                    guard item.isEnabled else { return }
                    triggerLightHaptic()
                    item.action()
                    if item.dismissOnTap {
                        store.dismissRadialPalette()
                    }
                } label: {
                    ZStack {
                        Circle()
                            .fill(
                                item.isActive
                                    ? item.accent
                                    : Color.white.opacity(item.isEnabled ? 0.13 : 0.05)
                            )
                            .frame(width: 42, height: 42)
                            .overlay(
                                Circle()
                                    .stroke(
                                        item.isActive ? Color.white.opacity(0.55) : Color.white.opacity(0.16),
                                        lineWidth: 1.1
                                    )
                            )
                            .shadow(
                                color: item.isActive ? item.accent.opacity(0.55) : .clear,
                                radius: 6,
                                y: 2
                            )

                        Image(systemName: item.systemImage)
                            .font(.system(size: 16, weight: .bold))
                            .foregroundColor(
                                item.isActive
                                    ? (item.isLightForegroundOnActive ? Color(hex: "#151B3C") : .white)
                                    : (item.isEnabled ? .white : .white.opacity(0.28))
                            )
                    }
                    .frame(width: 42, height: 42)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!item.isEnabled)
                .accessibilityLabel(item.label)
                .offset(x: dx, y: dy)
            }

            // Center Close Button (with subtle amber ring indicator when Whiteboard is active)
            Button {
                triggerLightHaptic()
                store.dismissRadialPalette()
            } label: {
                ZStack {
                    Circle()
                        .fill(Color(hex: "#0D122A").opacity(0.94))
                        .frame(width: 40, height: 40)
                        .overlay(
                            Circle()
                                .stroke(
                                    store.board.active ? Color(hex: "#F2B53C").opacity(0.88) : Color.white.opacity(0.26),
                                    lineWidth: store.board.active ? 1.8 : 1.1
                                )
                        )
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(.white.opacity(0.90))
                }
                .frame(width: 42, height: 42)
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭笔触轮盘")
        }
        .frame(width: diameter, height: diameter)
    }

    private func buildToolItems() -> [RadialToolItem] {
        [
            RadialToolItem(
                id: "pen",
                label: "钢笔",
                systemImage: "pencil.tip",
                accent: Color(hex: "#17B3A3"),
                isActive: store.activeTool == .pen,
                isEnabled: true,
                isLightForegroundOnActive: false,
                dismissOnTap: true,
                action: { store.selectTool(.pen) }
            ),
            RadialToolItem(
                id: "highlighter",
                label: "荧光笔",
                systemImage: "highlighter",
                accent: Color(hex: "#F2B53C"),
                isActive: store.activeTool == .highlighter,
                isEnabled: true,
                isLightForegroundOnActive: true,
                dismissOnTap: true,
                action: { store.selectTool(.highlighter) }
            ),
            RadialToolItem(
                id: "eraser",
                label: "橡皮",
                systemImage: "eraser",
                accent: Color(hex: "#E2E8F0"),
                isActive: store.activeTool == .eraser,
                isEnabled: true,
                isLightForegroundOnActive: true,
                dismissOnTap: true,
                action: { store.selectTool(.eraser) }
            ),
            RadialToolItem(
                id: "laser",
                label: "激光",
                systemImage: "laser.burst",
                accent: Color(hex: "#FF3B30"),
                isActive: store.activeTool == .laser,
                isEnabled: true,
                isLightForegroundOnActive: false,
                dismissOnTap: true,
                action: { store.selectTool(.laser) }
            ),
            RadialToolItem(
                id: "undo",
                label: "撤销",
                systemImage: "arrow.uturn.backward",
                accent: Color(hex: "#6366F1"),
                isActive: false,
                isEnabled: store.canUndo,
                isLightForegroundOnActive: false,
                dismissOnTap: false,
                action: { store.undo() }
            ),
        ]
    }

    private func triggerLightHaptic() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
}
