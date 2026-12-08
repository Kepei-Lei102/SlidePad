import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI

private enum Brand {
    static let navy = Color(red: 21.0 / 255.0, green: 27.0 / 255.0, blue: 60.0 / 255.0)
    static let teal = Color(red: 23.0 / 255.0, green: 179.0 / 255.0, blue: 163.0 / 255.0)
    static let coral = Color(red: 240.0 / 255.0, green: 101.0 / 255.0, blue: 91.0 / 255.0)
    static let gold = Color(red: 242.0 / 255.0, green: 181.0 / 255.0, blue: 60.0 / 255.0)
    static let indigo = Color(red: 99.0 / 255.0, green: 102.0 / 255.0, blue: 241.0 / 255.0)
    static let emerald = Color(red: 16.0 / 255.0, green: 185.0 / 255.0, blue: 129.0 / 255.0)
}

private struct CategorySwatch: Identifiable {
    let id: String
    let name: String
    var hex: String { id }
    var color: Color { Color.fromHex(hex) ?? Brand.teal }

    static let palette: [CategorySwatch] = [
        CategorySwatch(id: "#17B3A3", name: "青碧"),
        CategorySwatch(id: "#F2B53C", name: "琥珀"),
        CategorySwatch(id: "#6366F1", name: "靛蓝"),
        CategorySwatch(id: "#F0655B", name: "珊瑚"),
        CategorySwatch(id: "#10B981", name: "翠绿"),
        CategorySwatch(id: "#EC4899", name: "玫红"),
        CategorySwatch(id: "#0EA5E9", name: "天蓝"),
        CategorySwatch(id: "#8B5CF6", name: "紫罗兰"),
    ]
}

private extension Color {
    static func fromHex(_ hex: String) -> Color? {
        var cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("#") {
            cleaned.removeFirst()
        }
        if cleaned.count == 3 {
            cleaned = cleaned.map { "\($0)\($0)" }.joined()
        }
        guard cleaned.count == 6, let value = UInt64(cleaned, radix: 16) else {
            return nil
        }
        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        return Color(red: r, green: g, blue: b)
    }
}

struct MainDashboardView: View {
    private static let uncategorizedTag = "__uncategorized__"

    @ObservedObject var manager: ServerManager
    @ObservedObject var stageController: StageWindowController

    @State private var searchText = ""
    @State private var selectedCategory = ""
    @State private var showLogs = false
    @State private var showBackupQR = false
    @State private var expandConnectionCardWhenConnected = false
    @State private var isLibraryDropTargeted = false
    @State private var dropTargetedCategoryID: String? = nil
    @State private var copiedURL = false
    @State private var showAddCategorySheet = false
    @State private var renamingCategory: MacCategoryItem?
    @State private var showManageCategoriesSheet = false
    @State private var showClearLibraryAlert = false
    @State private var showClearInkConfirmation = false
    @State private var showClearCardsConfirmation = false

    private let ciContext = CIContext()

    private var categories: [MacCategoryItem] {
        manager.serverInfo?.categories ?? []
    }

    private var allDecks: [MacDeckItem] {
        manager.serverInfo?.decks ?? []
    }

    private var allPDFs: [MacPDFItem] {
        manager.serverInfo?.pdfs ?? []
    }

    private var categoryByID: [String: MacCategoryItem] {
        Dictionary(uniqueKeysWithValues: categories.map { ($0.id, $0) })
    }

    private var selectedCategoryItem: MacCategoryItem? {
        guard !selectedCategory.isEmpty, selectedCategory != Self.uncategorizedTag else { return nil }
        return categoryByID[selectedCategory]
    }

    private var selectedCategoryForAdding: String {
        selectedCategory == Self.uncategorizedTag ? "" : selectedCategory
    }

    private var uncategorizedCount: Int {
        let map = categoryByID
        let decksCount = allDecks.reduce(into: 0) { count, deck in
            if map[deck.effectiveCategory] == nil {
                count += 1
            }
        }
        let pdfsCount = allPDFs.reduce(into: 0) { count, pdf in
            if map[pdf.effectiveCategory] == nil {
                count += 1
            }
        }
        return decksCount + pdfsCount
    }

    private func deckCount(for categoryID: String) -> Int {
        allDecks.reduce(into: 0) { count, deck in
            if deck.effectiveCategory == categoryID {
                count += 1
            }
        }
    }

    private func pdfCount(for categoryID: String) -> Int {
        allPDFs.reduce(into: 0) { count, pdf in
            if pdf.effectiveCategory == categoryID {
                count += 1
            }
        }
    }

    private func itemCount(for categoryID: String) -> Int {
        deckCount(for: categoryID) + pdfCount(for: categoryID)
    }

    private func moveCategory(at index: Int, offset: Int) {
        let targetIndex = index + offset
        guard categories.indices.contains(index), categories.indices.contains(targetIndex) else { return }
        var ids = categories.map(\.id)
        ids.swapAt(index, targetIndex)
        manager.reorderCategories(ids: ids)
    }

    var body: some View {
        NavigationSplitView {
            leftSidebar
                .navigationSplitViewColumnWidth(min: 318, ideal: 348, max: 400)
        } detail: {
            deckLibrary
        }
        .searchable(
            text: $searchText,
            placement: .toolbar,
            prompt: "搜索课件标题、编号或文件名…"
        )
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    manager.refreshDirectory()
                } label: {
                    Label("刷新目录", systemImage: "arrow.clockwise")
                }
                .help("刷新当前课件目录 (⇧⌘R)")
                .disabled(!manager.isRunning || manager.isRefreshingDirectory)
            }
        }
        .onChange(of: categories) { _, newCategories in
            if selectedCategory == Self.uncategorizedTag {
                if newCategories.isEmpty || uncategorizedCount == 0 {
                    selectedCategory = ""
                }
            } else if !selectedCategory.isEmpty && !newCategories.contains(where: { $0.id == selectedCategory }) {
                selectedCategory = ""
            }
        }
        .onChange(of: uncategorizedCount) { _, newCount in
            if selectedCategory == Self.uncategorizedTag && (categories.isEmpty || newCount == 0) {
                selectedCategory = ""
            }
        }
        .onChange(of: manager.clients.pad) { oldCount, newCount in
            if oldCount == 0 && newCount > 0 {
                withAnimation(.easeInOut(duration: 0.2)) {
                    expandConnectionCardWhenConnected = false
                }
            }
        }
        .sheet(isPresented: $showAddCategorySheet) {
            CategoryEditorSheet(
                mode: .create,
                initialName: "",
                initialColor: CategorySwatch.palette[categories.count % CategorySwatch.palette.count].hex
            ) { name, color in
                manager.addCategory(name: name, color: color)
            }
        }
        .sheet(item: $renamingCategory) { cat in
            CategoryEditorSheet(
                mode: .rename,
                initialName: cat.name,
                initialColor: cat.color
            ) { name, color in
                manager.renameCategory(target: cat.id, name: name, color: color)
            }
        }
        .sheet(isPresented: $showManageCategoriesSheet) {
            CategoryManagerSheet(
                categories: categories,
                deckCountForID: { itemCount(for: $0) },
                onReorder: { ids in
                    manager.reorderCategories(ids: ids)
                },
                onAdd: { name, color in
                    manager.addCategory(name: name, color: color)
                },
                onRename: { target, name, color in
                    manager.renameCategory(target: target, name: name, color: color)
                },
                onDelete: { target in
                    if selectedCategory == target {
                        selectedCategory = ""
                    }
                    manager.removeCategory(target: target)
                }
            )
        }
        .alert("清空 SlidePad 课件列表？", isPresented: $showClearLibraryAlert) {
            Button("仅清空课件", role: .destructive) {
                manager.clearLibrary(clearCategories: false)
            }
            if !categories.isEmpty {
                Button("清空课件与分类", role: .destructive) {
                    selectedCategory = ""
                    manager.clearLibrary(clearCategories: true)
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("此操作仅清空 SlidePad 展示列表，绝不会删除磁盘上的任何原始课件或 PDF 文件。")
        }
        .confirmationDialog(
            "清空当前课件全部板书？",
            isPresented: $showClearInkConfirmation,
            titleVisibility: .visible
        ) {
            Button("清空板书", role: .destructive) {
                manager.clearCurrentDeckInk()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将清空当前课件全部页面的手写板书与草稿白板（不影响磁盘上的原始课件文件）。")
        }
        .confirmationDialog(
            "清除全部 \(manager.activeCardsCount) 张 AI 卡片？",
            isPresented: $showClearCardsConfirmation,
            titleVisibility: .visible
        ) {
            Button("清除全部 \(manager.activeCardsCount) 张 AI 卡片", role: .destructive) {
                manager.clearInjectedCards()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将移除当前课件上已注入的全部 AI 卡片，清除后如需展示需重新推送。")
        }
        .frame(minWidth: 980, minHeight: 640)
    }

    // MARK: - Left Control Panel

    private var leftSidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 9) {
                // Header & Service Status
                HStack(alignment: .center, spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [Brand.navy, Brand.navy.opacity(0.84)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: 34, height: 34)
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .stroke(Brand.teal.opacity(0.45), lineWidth: 1)
                            )
                        Image(systemName: "rectangle.on.rectangle.angled")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Brand.teal)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("SlidePad Mac")
                                .font(.title3.bold())
                            if manager.isRunning {
                                Text(":\(manager.port)")
                                    .font(.caption2.monospaced().weight(.semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Brand.teal.opacity(0.14), in: Capsule())
                                    .foregroundStyle(Brand.teal)
                            }
                        }
                        HStack(spacing: 6) {
                            Circle()
                                .fill(manager.isRunning ? Brand.teal : Brand.gold)
                                .frame(width: 7, height: 7)
                            Text(manager.statusMessage)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 4)

                    Button(manager.isRunning ? "重启" : "启动") {
                        manager.startServer()
                    }
                    .controlSize(.small)
                }

                // Live Device Badges
                HStack(spacing: 9) {
                    statusTile(
                        title: "投屏大屏",
                        value: stageStatusText,
                        online: stageController.isWindowVisible || manager.clients.stage > 0,
                        accent: Brand.teal
                    )
                    statusTile(
                        title: "iPad 手写端",
                        value: manager.clients.pad > 0 ? "已连接 (\(manager.clients.pad))" : "等待连接",
                        online: manager.clients.pad > 0,
                        accent: Brand.indigo
                    )
                }

                // Stage Window Controls (HDMI + Tencent Meeting + Quick Classroom Controls)
                GroupBox {
                    VStack(alignment: .leading, spacing: 6.5) {
                        Label("4K 投屏大屏窗口", systemImage: "play.display")
                            .font(.subheadline.weight(.semibold))

                        Button {
                            stageController.openStage(url: manager.stageURL)
                        } label: {
                            Label("打开纯净大屏窗口（腾讯会议共享）", systemImage: "macwindow")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Brand.teal)
                        .disabled(!manager.isRunning)

                        if stageController.availableScreens.count > 1 {
                            Button {
                                stageController.sendToExternalScreen(url: manager.stageURL)
                            } label: {
                                Label("一键全屏投到外接显示器", systemImage: "display.2")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .disabled(!manager.isRunning)

                            Menu {
                                ForEach(Array(stageController.availableScreens.enumerated()), id: \.offset) { idx, screen in
                                    let isExt = stageController.isExternalScreen(screen)
                                    let res = "\(Int(screen.frame.width))×\(Int(screen.frame.height))"
                                    let tag = isExt ? "外接无边框" : "内置全屏"
                                    Button {
                                        stageController.sendToScreen(screen, url: manager.stageURL)
                                    } label: {
                                        Label(
                                            "\(screen.localizedName) (\(res) · \(tag))",
                                            systemImage: isExt ? "tv" : "laptopcomputer"
                                        )
                                    }
                                    .tag(idx)
                                }
                            } label: {
                                HStack {
                                    Label("选择显示器投屏", systemImage: "rectangle.connected.to.line.below")
                                    Spacer()
                                    Text("\(stageController.availableScreens.count) 块屏幕")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity)
                            }
                            .menuStyle(.borderlessButton)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
                            .overlay(
                                RoundedRectangle(cornerRadius: 7)
                                    .stroke(Color.primary.opacity(0.1), lineWidth: 1)
                            )
                            .disabled(!manager.isRunning)
                        } else {
                            Button {
                                stageController.sendToExternalScreen(url: manager.stageURL)
                            } label: {
                                Label("全屏打开大屏窗口", systemImage: "display")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .disabled(!manager.isRunning)
                        }

                        if stageController.isExternalBorderless {
                            Button {
                                stageController.restoreWindowedMode()
                            } label: {
                                Label("退出外接全屏 · 恢复 16:9 窗口", systemImage: "arrow.down.right.and.arrow.up.left")
                                    .frame(maxWidth: .infinity)
                            }
                            .controlSize(.small)
                        }

                        Toggle("iPad 切课时自动打开大屏", isOn: $manager.autoOpenStageOnRemoteDeck)
                            .toggleStyle(.checkbox)
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        Divider()

                        // Compact 课堂快捷控制: Blank Screen + Countdown Timer
                        classroomQuickControlsRow

                        if manager.isRunning && (!manager.activeDeck.isEmpty || manager.activeCardsCount > 0) {
                            presentationExportAndCardsRow
                        }

                        if stageController.isWindowVisible {
                            Divider()
                            HStack {
                                if let screenName = stageController.currentScreenName {
                                    Text("当前：\(screenName)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Button("关闭大屏", role: .destructive) {
                                    stageController.closeStage()
                                }
                                .controlSize(.small)
                            }
                        }
                    }
                    .padding(2)
                }

                // iPad Connection Card: auto-collapses to a 1-line pill when iPad is connected
                ipadConnectionSection

                // Slides Directory Management: daily actions up front, destructive & low-frequency in gear Menu
                GroupBox {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Label("课件目录", systemImage: "folder")
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                            Menu {
                                Button {
                                    manager.pickDirectoryPanel()
                                } label: {
                                    Label("更换目录…", systemImage: "folder.badge.gearshape")
                                }

                                if manager.recentDirectories.count > 1 {
                                    Menu {
                                        ForEach(manager.recentDirectories, id: \.self) { path in
                                            Button(path) {
                                                manager.changeDirectory(to: path)
                                            }
                                        }
                                    } label: {
                                        Label("最近使用的目录", systemImage: "clock.arrow.circlepath")
                                    }
                                }

                                Divider()

                                Button {
                                    NSWorkspace.shared.open(manager.localBaseURL.appendingPathComponent("__slidepad__/"))
                                } label: {
                                    Label("浏览器控制台", systemImage: "safari")
                                }
                                .disabled(!manager.isRunning)

                                Button {
                                    showLogs.toggle()
                                } label: {
                                    Label(showLogs ? "隐藏日志" : "查看日志", systemImage: "terminal")
                                }

                                Divider()

                                Button(role: .destructive) {
                                    showClearLibraryAlert = true
                                } label: {
                                    Label("清空列表…", systemImage: "trash")
                                }
                                .disabled(
                                    !manager.isRunning
                                        || (allDecks.isEmpty && allPDFs.isEmpty && categories.isEmpty)
                                )
                            } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: "gearshape")
                                        .font(.caption)
                                    Text("更多")
                                        .font(.caption.weight(.medium))
                                }
                                .foregroundStyle(.secondary)
                            }
                            .menuStyle(.borderlessButton)
                            .fixedSize()
                            .help("更换目录、浏览器控制台、查看日志与清空列表")
                        }

                        Text(manager.slidesDirectory)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(manager.slidesDirectory)

                        HStack(spacing: 8) {
                            Button {
                                manager.addFileFromPanel(category: selectedCategoryForAdding)
                            } label: {
                                Label("添加文件", systemImage: "plus")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .disabled(!manager.isRunning)
                            .help(
                                selectedCategoryItem.map { "选择一个或多个独立 HTML 课件或 PDF 文件添加到「\($0.name)」" }
                                    ?? "选择一个或多个独立 HTML 课件或 PDF 文件添加到列表"
                            )

                            Button {
                                showClearInkConfirmation = true
                            } label: {
                                Label(
                                    manager.clearDeckDone ? "已清空板书" : "清空板书",
                                    systemImage: manager.clearDeckDone ? "checkmark.circle.fill" : "eraser"
                                )
                                .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .disabled(
                                !manager.isRunning
                                    || manager.isClearingDeck
                                    || (manager.activeDeck.isEmpty && manager.clients.stage == 0 && manager.clients.pad == 0)
                            )
                            .help("清空当前课件全部页面的板书与草稿白板（仅本次上课保留，重启自动清零）")
                        }
                        .controlSize(.small)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(2)
                }

                if showLogs {
                    ScrollView {
                        Text(manager.logs.isEmpty ? "暂无日志" : manager.logs.joined(separator: "\n"))
                            .font(.system(size: 10, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(height: 115)
                    .padding(8)
                    .background(Color.black.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                }
            }
            .padding(12)
        }
    }

    @ViewBuilder
    private var classroomQuickControlsRow: some View {
        let isBlanked = manager.blankMode != "none"
        let blankLabel: String = {
            switch manager.blankMode {
            case "black": return "黑屏中 · 恢复"
            case "white": return "白屏中 · 恢复"
            default: return "黑屏暂停"
            }
        }()
        let blankIcon: String = {
            switch manager.blankMode {
            case "black": return "eye.slash.fill"
            case "white": return "sun.max.fill"
            default: return "moon.fill"
            }
        }()

        HStack(spacing: 8) {
            if isBlanked {
                Button {
                    manager.setBlankMode("none")
                } label: {
                    Label(blankLabel, systemImage: blankIcon)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(manager.blankMode == "white" ? Brand.gold : Brand.coral)
                .controlSize(.small)
                .disabled(!manager.isRunning)
                .help("点击恢复大屏画面（大屏快捷键 B 黑屏 / W 白屏 / Esc 恢复）")
                .contextMenu {
                    Button("恢复画面") { manager.setBlankMode("none") }
                    Button("黑屏暂停 (B)") { manager.setBlankMode("black") }
                    Button("白屏暂停 (W)") { manager.setBlankMode("white") }
                }
            } else {
                Button {
                    manager.setBlankMode("black")
                } label: {
                    Label(blankLabel, systemImage: blankIcon)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!manager.isRunning)
                .help("黑屏暂停大屏画面（大屏快捷键 B 黑屏 / W 白屏 / Esc 恢复）")
                .contextMenu {
                    Button("黑屏暂停 (B)") { manager.setBlankMode("black") }
                    Button("白屏暂停 (W)") { manager.setBlankMode("white") }
                }
            }

            classroomTimerMenu
        }
    }

    @ViewBuilder
    private var classroomTimerMenu: some View {
        Menu {
            Button("1 分钟") { manager.controlTimer(action: "start", seconds: 60) }
            Button("3 分钟") { manager.controlTimer(action: "start", seconds: 180) }
            Button("5 分钟") { manager.controlTimer(action: "start", seconds: 300) }
            Button("10 分钟") { manager.controlTimer(action: "start", seconds: 600) }

            if manager.timerActive {
                Divider()
                Button(manager.timerRunning ? "暂停" : "继续") {
                    manager.controlTimer(action: manager.timerRunning ? "pause" : "resume")
                }
                Button("清除", role: .destructive) {
                    manager.controlTimer(action: "clear")
                }
            }
        } label: {
            if manager.timerActive && manager.timerRunning {
                TimelineView(.periodic(from: .now, by: 0.5)) { context in
                    timerMenuLabelContent(at: context.date)
                }
            } else {
                timerMenuLabelContent(at: Date())
            }
        }
        .menuStyle(.borderlessButton)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(timerMenuBackgroundColor, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(timerMenuBorderColor, lineWidth: 1)
        )
        .controlSize(.small)
        .disabled(!manager.isRunning)
        .help("启动、暂停或清除同步课堂倒计时")
    }

    private func timerMenuLabelContent(at now: Date) -> some View {
        let remaining = manager.effectiveTimerRemaining(at: now)
        let accent: Color = {
            guard manager.timerActive else { return .primary }
            if remaining <= 0 { return Brand.coral }
            if remaining <= 30 { return Brand.gold }
            return Brand.teal
        }()
        return HStack(spacing: 4) {
            Image(systemName: manager.timerActive ? (manager.timerRunning ? "timer" : "pause.circle.fill") : "timer")
                .font(.caption.weight(.semibold))
                .foregroundStyle(accent)
            if manager.timerActive {
                Text(manager.formattedTimerText(at: now))
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(accent)
                    .lineLimit(1)
            } else {
                Text("课堂倒计时")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var timerMenuBackgroundColor: Color {
        guard manager.timerActive else { return Color(nsColor: .controlBackgroundColor) }
        let rem = manager.effectiveTimerRemaining()
        if rem <= 0 { return Brand.coral.opacity(0.14) }
        if rem <= 30 { return Brand.gold.opacity(0.14) }
        return Brand.teal.opacity(0.14)
    }

    private var timerMenuBorderColor: Color {
        guard manager.timerActive else { return Color.primary.opacity(0.12) }
        let rem = manager.effectiveTimerRemaining()
        if rem <= 0 { return Brand.coral.opacity(0.45) }
        if rem <= 30 { return Brand.gold.opacity(0.45) }
        return Brand.teal.opacity(0.42)
    }

    @ViewBuilder
    private var presentationExportAndCardsRow: some View {
        let hasInlineExportReveal = !manager.lastLibraryNoticeIsError && manager.lastExportedPDFURL != nil
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if !manager.activeDeck.isEmpty {
                    exportAnnotatedPDFControl
                }
                if hasInlineExportReveal && manager.activeCardsCount == 0 {
                    exportedInlineRevealButton
                }
                if manager.activeCardsCount > 0 {
                    activeCardsBadge
                }
            }
            if hasInlineExportReveal && manager.activeCardsCount > 0 {
                exportedInlineRevealButton
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .animation(.easeInOut(duration: 0.18), value: manager.lastExportedPDFURL)
    }

    private var exportAnnotatedPDFLabel: some View {
        HStack(spacing: 4) {
            if manager.isExportingPDF {
                ProgressView()
                    .controlSize(.mini)
            } else {
                Image(systemName: "square.and.arrow.up")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Brand.teal)
            }
            Text(manager.isExportingPDF ? "导出中…" : "导出板书 PDF")
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var exportAnnotatedPDFControl: some View {
        let isDisabled = !manager.isRunning || manager.isExportingPDF
        if manager.isActiveDeckPDF {
            Menu {
                Button {
                    manager.exportAnnotatedPDF(scope: "annotated")
                } label: {
                    Label("导出有板书的页面 (PDF)", systemImage: "pencil.and.outline")
                }
                Button {
                    manager.exportAnnotatedPDF(scope: "all")
                } label: {
                    Label("导出完整 PDF（含全部页面）", systemImage: "doc.richtext")
                }
            } label: {
                exportAnnotatedPDFLabel
            }
            .menuStyle(.borderlessButton)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(Color.primary.opacity(0.12), lineWidth: 1)
            )
            .controlSize(.small)
            .opacity(isDisabled ? 0.55 : 1.0)
            .disabled(isDisabled)
            .help("导出当前 PDF 的板书页面或完整 PDF（含全部页面）")
        } else {
            Button {
                manager.exportAnnotatedPDF(scope: "annotated")
            } label: {
                exportAnnotatedPDFLabel
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(Color.primary.opacity(0.12), lineWidth: 1)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity)
            .controlSize(.small)
            .opacity(isDisabled ? 0.55 : 1.0)
            .disabled(isDisabled)
            .help("导出有板书的页面 (PDF)")
        }
    }

    private var exportedInlineRevealButton: some View {
        Button {
            manager.revealLastExportedPDF()
        } label: {
            HStack(spacing: 4) {
                Text("✓ 已导出 · 访达")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Brand.teal)
                    .lineLimit(1)
                Image(systemName: "arrow.up.forward.square")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Brand.teal)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Brand.teal.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(Brand.teal.opacity(0.35), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .help("在访达中显示刚导出的板书 PDF")
        .transition(.opacity.combined(with: .scale(scale: 0.96)))
    }

    @ViewBuilder
    private var activeCardsBadge: some View {
        Button {
            showClearCardsConfirmation = true
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "sparkles")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Brand.indigo)
                Text("AI 卡片 · \(manager.activeCardsCount)")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(Brand.indigo)
                    .lineLimit(1)
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(Brand.indigo.opacity(0.85))
                    .frame(width: 18, height: 18)
                    .background(Brand.indigo.opacity(0.14), in: Circle())
            }
            .padding(.leading, 8)
            .padding(.trailing, 4)
            .frame(minWidth: 24, minHeight: 24)
            .background(Brand.indigo.opacity(0.12), in: Capsule())
            .overlay(
                Capsule()
                    .stroke(Brand.indigo.opacity(0.35), lineWidth: 1)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(manager.isClearingCards)
        .fixedSize(horizontal: true, vertical: false)
        .help("点击清除当前课件的全部 \(manager.activeCardsCount) 张 AI 注入卡片")
    }

    @ViewBuilder
    private var ipadConnectionSection: some View {
        if manager.clients.pad > 0 && !expandConnectionCardWhenConnected {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    expandConnectionCardWhenConnected = true
                }
            } label: {
                HStack(spacing: 8) {
                    Circle()
                        .fill(Brand.teal)
                        .frame(width: 7, height: 7)
                    Text("iPad 已连接 (\(manager.clients.pad)) · AWDL / 局域网")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Brand.teal)
                        .lineLimit(1)
                    Spacer()
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity)
                .background(Brand.teal.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Brand.teal.opacity(0.32), lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .help("展开查看 iPad 直连状态、局域网地址或备用二维码")
        } else {
            GroupBox {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Label("连接 iPad", systemImage: "ipad.and.iphone")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        if manager.p2pTunnel.isAdvertisingP2P && manager.p2pTunnel.activeRelayCount > 0 {
                            Text("\(manager.p2pTunnel.activeRelayCount) 条直连")
                                .font(.caption2.monospacedDigit().weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Brand.teal.opacity(0.16), in: Capsule())
                                .foregroundStyle(Brand.teal)
                        }
                        if manager.clients.pad > 0 {
                            Button {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    expandConnectionCardWhenConnected = false
                                }
                            } label: {
                                Image(systemName: "chevron.up")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("收起连接卡片")
                        }
                    }

                    // Primary: Apple Peer-to-Peer Wi-Fi (AWDL) direct tunnel highlight
                    HStack(alignment: .top, spacing: 8) {
                        ZStack {
                            Circle()
                                .fill((manager.p2pTunnel.isAdvertisingP2P ? Brand.teal : Brand.gold).opacity(0.16))
                                .frame(width: 24, height: 24)
                            Image(systemName: "dot.radiowaves.left.and.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(manager.p2pTunnel.isAdvertisingP2P ? Brand.teal : Brand.gold)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(manager.p2pTunnel.isAdvertisingP2P ? Brand.teal : Brand.gold)
                                    .frame(width: 6, height: 6)
                                Text(
                                    manager.p2pTunnel.isAdvertisingP2P
                                        ? "AWDL 点对点直连已开启"
                                        : manager.p2pTunnel.p2pStatusText
                                )
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(manager.p2pTunnel.isAdvertisingP2P ? Brand.teal : .secondary)
                                .lineLimit(1)
                            }
                            Text(
                                manager.p2pTunnel.isAdvertisingP2P
                                    ? "开启 Wi-Fi 与蓝牙后，打开 iPad 端 SlidePad 即可一键直连，不影响上网与会议。"
                                    : "同步服务就绪后自动开启 AWDL 点对点直连隧道。"
                            )
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(6.5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        (manager.p2pTunnel.isAdvertisingP2P ? Brand.teal : Brand.gold).opacity(0.08),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(
                                (manager.p2pTunnel.isAdvertisingP2P ? Brand.teal : Brand.gold).opacity(0.32),
                                lineWidth: 1
                            )
                    )

                    // Backup: Classic Bonjour LAN/USB discovery status
                    HStack(spacing: 6) {
                        Image(systemName: "network")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("局域网 / USB Bonjour 备用")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(manager.isRunning ? "广播中" : "未启动")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(
                                (manager.isRunning ? Brand.teal : Brand.gold).opacity(0.14),
                                in: Capsule()
                            )
                            .foregroundStyle(manager.isRunning ? Brand.teal : Brand.gold)
                    }

                    DisclosureGroup("扫码连接（备用 Safari / 局域网 / USB）", isExpanded: $showBackupQR) {
                        VStack(spacing: 8) {
                            if let ips = manager.serverInfo?.lanIps, ips.count > 1 {
                                Picker("网卡", selection: $manager.selectedIP) {
                                    ForEach(ips) { item in
                                        Text("\(item.label) · \(item.ip)").tag(item.ip)
                                    }
                                }
                                .pickerStyle(.menu)
                                .controlSize(.small)
                            }

                            if manager.isRunning, let qrImg = makeQRImage(from: manager.padConnectURL) {
                                Image(nsImage: qrImg)
                                    .interpolation(.none)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: 140, height: 140)
                                    .padding(6)
                                    .background(Color.white, in: RoundedRectangle(cornerRadius: 10))
                                    .shadow(color: Color.black.opacity(0.08), radius: 4, y: 2)
                            }

                            HStack(spacing: 6) {
                                Text(manager.padConnectURL)
                                    .font(.caption2.monospaced())
                                    .textSelection(.enabled)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Button(copiedURL ? "已复制" : "复制") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(manager.padConnectURL, forType: .string)
                                    copiedURL = true
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                                        copiedURL = false
                                    }
                                }
                                .controlSize(.mini)
                            }
                        }
                        .padding(.top, 6)
                    }
                    .font(.caption.weight(.medium))
                }
                .padding(2)
            }
        }
    }

    private var stageStatusText: String {
        if stageController.isExternalBorderless {
            return "外接全屏"
        }
        if stageController.isWindowVisible || manager.clients.stage > 0 {
            return "已就绪"
        }
        return "未打开"
    }

    // MARK: - Right Searchable Deck Library

    private var categoryBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                CategoryPillButton(
                    title: "全部",
                    count: allDecks.count + allPDFs.count,
                    accent: Brand.teal,
                    showDot: false,
                    isSelected: selectedCategory.isEmpty
                ) {
                    selectedCategory = ""
                }

                ForEach(Array(categories.enumerated()), id: \.element.id) { index, cat in
                    let catColor = Color.fromHex(cat.color) ?? Brand.teal
                    CategoryPillButton(
                        title: cat.name,
                        count: itemCount(for: cat.id),
                        accent: catColor,
                        showDot: true,
                        isSelected: selectedCategory == cat.id,
                        isDropTargeted: dropTargetedCategoryID == cat.id
                    ) {
                        selectedCategory = cat.id
                    }
                    .dropDestination(for: URL.self) { items, _ in
                        guard manager.isRunning, !items.isEmpty else { return false }
                        manager.addDroppedURLs(items, category: cat.id)
                        return true
                    } isTargeted: { targeted in
                        withAnimation(.easeInOut(duration: 0.14)) {
                            if targeted {
                                dropTargetedCategoryID = cat.id
                            } else if dropTargetedCategoryID == cat.id {
                                dropTargetedCategoryID = nil
                            }
                        }
                    }
                    .contextMenu {
                        Button {
                            renamingCategory = cat
                        } label: {
                            Label("重命名 / 换色…", systemImage: "pencil")
                        }

                        if index > 0 {
                            Button {
                                moveCategory(at: index, offset: -1)
                            } label: {
                                Label("左移", systemImage: "arrow.left")
                            }
                        }

                        if index < categories.count - 1 {
                            Button {
                                moveCategory(at: index, offset: 1)
                            } label: {
                                Label("右移", systemImage: "arrow.right")
                            }
                        }

                        Divider()

                        Button(role: .destructive) {
                            if selectedCategory == cat.id {
                                selectedCategory = ""
                            }
                            manager.removeCategory(target: cat.id)
                        } label: {
                            Label("删除分类", systemImage: "trash")
                        }
                    }
                }

                if !categories.isEmpty && uncategorizedCount > 0 {
                    CategoryPillButton(
                        title: "未分类",
                        count: uncategorizedCount,
                        accent: Color.secondary,
                        showDot: false,
                        isSelected: selectedCategory == Self.uncategorizedTag,
                        isDropTargeted: dropTargetedCategoryID == Self.uncategorizedTag
                    ) {
                        selectedCategory = Self.uncategorizedTag
                    }
                    .dropDestination(for: URL.self) { items, _ in
                        guard manager.isRunning, !items.isEmpty else { return false }
                        manager.addDroppedURLs(items, category: "")
                        return true
                    } isTargeted: { targeted in
                        withAnimation(.easeInOut(duration: 0.14)) {
                            if targeted {
                                dropTargetedCategoryID = Self.uncategorizedTag
                            } else if dropTargetedCategoryID == Self.uncategorizedTag {
                                dropTargetedCategoryID = nil
                            }
                        }
                    }
                }

                Button {
                    showAddCategorySheet = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus")
                            .font(.caption.weight(.semibold))
                        Text("分类")
                            .font(.caption.weight(.medium))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5.5)
                    .foregroundStyle(.secondary)
                    .background(
                        Capsule()
                            .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                            .foregroundStyle(Color.primary.opacity(0.2))
                    )
                }
                .buttonStyle(.plain)
                .disabled(!manager.isRunning)
                .help("新建自定义课件分类")

                if !categories.isEmpty {
                    Button {
                        showManageCategoriesSheet = true
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "slider.horizontal.3")
                                .font(.caption.weight(.medium))
                            Text("管理")
                                .font(.caption.weight(.medium))
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5.5)
                        .foregroundStyle(.secondary)
                        .background(Color(nsColor: .controlBackgroundColor), in: Capsule())
                        .overlay(
                            Capsule()
                                .stroke(Color.primary.opacity(0.1), lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(!manager.isRunning)
                    .help("管理、排序或重命名分类")
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 9)
        }
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.55))
    }

    private var deckLibrary: some View {
        VStack(spacing: 0) {
            // Custom horizontal category bar
            categoryBar

            Divider()

            ZStack {
                VStack(spacing: 0) {
                    // Subtle summary ribbon
                    HStack(spacing: 10) {
                        HStack(spacing: 6) {
                            if !filteredDecks.isEmpty && !filteredPDFs.isEmpty {
                                Text("\(filteredDecks.count) 套课件")
                                    .font(.callout.weight(.semibold))
                                Text("· \(filteredPDFs.count) 份 PDF")
                                    .font(.callout.weight(.semibold))
                                    .foregroundStyle(Brand.coral)
                            } else if !filteredPDFs.isEmpty {
                                Text("\(filteredPDFs.count) 份 PDF")
                                    .font(.callout.weight(.semibold))
                                    .foregroundStyle(Brand.coral)
                            } else {
                                Text("\(filteredDecks.count) 套课件")
                                    .font(.callout.weight(.semibold))
                            }
                            if let currentCat = selectedCategoryItem {
                                HStack(spacing: 4) {
                                    Circle()
                                        .fill(Color.fromHex(currentCat.color) ?? Brand.teal)
                                        .frame(width: 6, height: 6)
                                    Text(currentCat.name)
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.secondary)
                                }
                            } else if selectedCategory == Self.uncategorizedTag {
                                Text("未分类")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Spacer()

                        if let notice = manager.lastLibraryNotice {
                            let accent = manager.lastLibraryNoticeIsError ? Brand.coral : Brand.teal
                            HStack(spacing: 6) {
                                Image(systemName: manager.lastLibraryNoticeIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(accent)
                                Text(notice)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                if !manager.lastLibraryNoticeIsError, manager.lastExportedPDFURL != nil {
                                    Button {
                                        manager.revealLastExportedPDF()
                                    } label: {
                                        HStack(spacing: 3) {
                                            Image(systemName: "folder")
                                                .font(.system(size: 10, weight: .semibold))
                                            Text("在访达中显示")
                                                .font(.caption.weight(.semibold))
                                        }
                                        .foregroundStyle(Brand.teal)
                                    }
                                    .buttonStyle(.plain)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .help("在访达中显示刚导出的板书 PDF")
                                }
                                Button {
                                    manager.dismissLibraryNotice()
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help("关闭提示")
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(accent.opacity(0.14), in: Capsule())
                            .overlay(Capsule().stroke(accent.opacity(0.38), lineWidth: 1))
                            .transition(.opacity.combined(with: .scale(scale: 0.96)))
                        }

                        if !manager.activeDeck.isEmpty {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(Brand.gold)
                                    .frame(width: 7, height: 7)
                                Text("当前演示：\(activeDeckTitle)")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Brand.gold.opacity(0.14), in: Capsule())
                            .overlay(Capsule().stroke(Brand.gold.opacity(0.35), lineWidth: 1))
                        }
                    }
                    .animation(.easeInOut(duration: 0.2), value: manager.lastLibraryNotice)
                    .animation(.easeInOut(duration: 0.2), value: manager.lastExportedPDFURL)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 9)

                    Divider()

                    if filteredDecks.isEmpty && filteredPDFs.isEmpty {
                        if !manager.isRunning {
                            ContentUnavailableView(
                                "正在启动同步服务…",
                                systemImage: "antenna.radiowaves.left.and.right",
                                description: Text(manager.statusMessage)
                            )
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else if allDecks.isEmpty && allPDFs.isEmpty {
                            ContentUnavailableView {
                                Label("课件库为空", systemImage: "rectangle.stack.badge.plus")
                            } description: {
                                Text("拖拽 HTML / PDF 文件或文件夹到此处，或点击「+ 添加文件」导入课件。")
                            } actions: {
                                Button("+ 添加文件") {
                                    manager.addFileFromPanel(category: selectedCategoryForAdding)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(Brand.teal)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            ContentUnavailableView {
                                Label("当前分类或搜索条件下暂无课件", systemImage: "doc.text.magnifyingglass")
                            } description: {
                                Text("尝试切换其他分类、清空搜索词，或直接拖拽 HTML / PDF 文件到此处导入。")
                            } actions: {
                                if !selectedCategory.isEmpty || !searchText.isEmpty {
                                    Button("查看全部课件") {
                                        selectedCategory = ""
                                        searchText = ""
                                    }
                                    .buttonStyle(.bordered)
                                }
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    } else {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 20) {
                                if !filteredDecks.isEmpty {
                                    VStack(alignment: .leading, spacing: 12) {
                                        if !filteredPDFs.isEmpty {
                                            sectionHeader(
                                                title: "HTML 课件",
                                                count: filteredDecks.count,
                                                systemImage: "rectangle.stack",
                                                accent: Brand.teal
                                            )
                                        }

                                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 262), spacing: 14)], spacing: 14) {
                                            ForEach(filteredDecks) { deck in
                                                let resolvedCategory = categoryByID[deck.effectiveCategory]
                                                DeckCardView(
                                                    deck: deck,
                                                    category: resolvedCategory,
                                                    categories: categories,
                                                    isActive: manager.activeDeck == deck.file,
                                                    onOpen: { audience in
                                                        manager.openDeck(deck, audience: audience)
                                                    },
                                                    onAssignCategory: { catID in
                                                        manager.assignCategory(target: deck.file, category: catID)
                                                    },
                                                    onRemove: {
                                                        manager.removeLibraryItem(target: deck.file)
                                                    }
                                                )
                                            }
                                        }
                                    }
                                }

                                if !filteredPDFs.isEmpty {
                                    VStack(alignment: .leading, spacing: 12) {
                                        sectionHeader(
                                            title: "PDF 文档",
                                            count: filteredPDFs.count,
                                            systemImage: "doc.richtext",
                                            accent: Brand.coral
                                        )

                                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 262), spacing: 14)], spacing: 14) {
                                            ForEach(filteredPDFs) { pdf in
                                                let resolvedCategory = categoryByID[pdf.effectiveCategory]
                                                PDFCardView(
                                                    pdf: pdf,
                                                    category: resolvedCategory,
                                                    categories: categories,
                                                    isActive: manager.activeDeck == pdf.file,
                                                    onOpen: {
                                                        manager.openPDF(pdf)
                                                    },
                                                    onPreview: {
                                                        manager.previewPDFInBrowser(pdf)
                                                    },
                                                    onPreviewAnswer: {
                                                        manager.previewPDFAnswerInBrowser(pdf)
                                                    },
                                                    onAssignCategory: { catID in
                                                        manager.assignCategory(target: pdf.file, category: catID)
                                                    },
                                                    onRemove: {
                                                        manager.removeLibraryItem(target: pdf.file)
                                                    }
                                                )
                                            }
                                        }
                                    }
                                }
                            }
                            .padding(18)
                        }
                    }
                }

                if isLibraryDropTargeted {
                    ZStack {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Brand.teal.opacity(0.14))
                            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [8, 5]))
                                    .foregroundStyle(Brand.teal)
                            )

                        VStack(spacing: 10) {
                            Image(systemName: "arrow.down.doc.fill")
                                .font(.system(size: 34, weight: .semibold))
                                .foregroundStyle(Brand.teal)
                            Text("松开添加到课件库")
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text(
                                selectedCategoryItem.map { "将自动归入「\($0.name)」分类" }
                                    ?? "支持 HTML、PDF 文件或整个文件夹"
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        .padding(24)
                    }
                    .padding(14)
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.16), value: isLibraryDropTargeted)
            .dropDestination(for: URL.self) { items, _ in
                guard manager.isRunning, !items.isEmpty else { return false }
                manager.addDroppedURLs(items, category: selectedCategoryForAdding)
                return true
            } isTargeted: { targeted in
                isLibraryDropTargeted = targeted
            }
        }
    }

    private func sectionHeader(title: String, count: Int, systemImage: String, accent: Color) -> some View {
        HStack(spacing: 7) {
            Image(systemName: systemImage)
                .font(.caption.weight(.semibold))
                .foregroundStyle(accent)
            Text("\(title) (\(count))")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
        }
    }

    private var activeDeckTitle: String {
        if let match = allDecks.first(where: { $0.file == manager.activeDeck }) {
            return match.code.isEmpty ? match.topic : "\(match.code) · \(match.topic)"
        }
        if let match = allPDFs.first(where: { $0.file == manager.activeDeck }) {
            return match.code.isEmpty ? match.displayTitle : "\(match.code) · \(match.displayTitle)"
        }
        return manager.activeDeck
    }

    private var filteredDecks: [MacDeckItem] {
        let map = categoryByID
        return allDecks.filter { d in
            if selectedCategory == Self.uncategorizedTag {
                if map[d.effectiveCategory] != nil { return false }
            } else if !selectedCategory.isEmpty && d.effectiveCategory != selectedCategory {
                return false
            }
            guard !searchText.isEmpty else { return true }
            let q = searchText.lowercased()
            let catName = map[d.effectiveCategory]?.name.lowercased() ?? ""
            return d.code.lowercased().contains(q)
                || d.topic.lowercased().contains(q)
                || d.file.lowercased().contains(q)
                || catName.contains(q)
        }
    }

    private var filteredPDFs: [MacPDFItem] {
        let map = categoryByID
        return allPDFs.filter { pdf in
            if selectedCategory == Self.uncategorizedTag {
                if map[pdf.effectiveCategory] != nil { return false }
            } else if !selectedCategory.isEmpty && pdf.effectiveCategory != selectedCategory {
                return false
            }
            guard !searchText.isEmpty else { return true }
            let q = searchText.lowercased()
            let catName = map[pdf.effectiveCategory]?.name.lowercased() ?? ""
            return pdf.code.lowercased().contains(q)
                || pdf.topic.lowercased().contains(q)
                || pdf.file.lowercased().contains(q)
                || pdf.displayFileName.lowercased().contains(q)
                || catName.contains(q)
        }
    }

    private func statusTile(title: String, value: String, online: Bool, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Circle()
                    .fill(online ? accent : Color.gray.opacity(0.5))
                    .frame(width: 7, height: 7)
                Text(value)
                    .font(.caption.bold())
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(online ? accent.opacity(0.32) : Color.primary.opacity(0.06), lineWidth: 1)
        )
    }

    private func makeQRImage(from string: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let cgImg = ciContext.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cgImg, size: NSSize(width: 146, height: 146))
    }
}

// MARK: - Category Bar Pill & Sheets

private struct CategoryPillButton: View {
    let title: String
    let count: Int
    let accent: Color
    let showDot: Bool
    let isSelected: Bool
    var isDropTargeted: Bool = false
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if showDot {
                    Circle()
                        .fill(accent)
                        .frame(width: 7, height: 7)
                }

                Text(title)
                    .font(.caption.weight((isSelected || isDropTargeted) ? .semibold : .medium))
                    .foregroundStyle((isSelected || isDropTargeted) ? accent : .primary)
                    .lineLimit(1)

                Text("\(count)")
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 1)
                    .background(
                        ((isSelected || isDropTargeted) ? accent.opacity(0.2) : Color.primary.opacity(0.07)),
                        in: Capsule()
                    )
                    .foregroundStyle((isSelected || isDropTargeted) ? accent : .secondary)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 5.5)
            .background(
                Capsule()
                    .fill(
                        isDropTargeted
                            ? accent.opacity(0.22)
                            : (isSelected
                                ? accent.opacity(0.14)
                                : (isHovering ? Color(nsColor: .controlBackgroundColor) : Color(nsColor: .controlBackgroundColor).opacity(0.75)))
                    )
            )
            .overlay(
                Capsule()
                    .stroke(
                        isDropTargeted
                            ? accent
                            : (isSelected
                                ? accent.opacity(0.55)
                                : (isHovering ? Color.primary.opacity(0.18) : Color.primary.opacity(0.09))),
                        lineWidth: isDropTargeted ? 2 : (isSelected ? 1.25 : 1)
                    )
            )
            .scaleEffect(isDropTargeted ? 1.04 : 1.0)
            .shadow(color: isDropTargeted ? accent.opacity(0.32) : .clear, radius: 6, y: 1)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovering = hovering
        }
    }
}

private struct CategoryEditorSheet: View {
    enum Mode {
        case create
        case rename

        var title: String {
            switch self {
            case .create: return "新建分类"
            case .rename: return "重命名 / 换色"
            }
        }

        var confirmTitle: String {
            switch self {
            case .create: return "创建"
            case .rename: return "保存"
            }
        }
    }

    let mode: Mode
    let onSave: (String, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var selectedHex: String

    init(mode: Mode, initialName: String, initialColor: String, onSave: @escaping (String, String) -> Void) {
        self.mode = mode
        self.onSave = onSave
        _name = State(initialValue: initialName)
        _selectedHex = State(initialValue: initialColor.isEmpty ? CategorySwatch.palette[0].hex : initialColor)
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var previewColor: Color {
        Color.fromHex(selectedHex) ?? Brand.teal
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(mode.title)
                    .font(.headline)
                Spacer()
                HStack(spacing: 6) {
                    Circle()
                        .fill(previewColor)
                        .frame(width: 7, height: 7)
                    Text(trimmedName.isEmpty ? "分类预览" : trimmedName)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(previewColor)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(previewColor.opacity(0.14), in: Capsule())
                .overlay(Capsule().stroke(previewColor.opacity(0.45), lineWidth: 1))
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("分类名称")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                TextField("例如：公开课、复习专题、实验演示…", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        submit()
                    }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("标签配色")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    ForEach(CategorySwatch.palette) { swatch in
                        let isChosen = swatch.hex.caseInsensitiveCompare(selectedHex) == .orderedSame
                        Button {
                            selectedHex = swatch.hex
                        } label: {
                            ZStack {
                                Circle()
                                    .fill(swatch.color)
                                    .frame(width: 24, height: 24)
                                if isChosen {
                                    Circle()
                                        .strokeBorder(Color.white, lineWidth: 2)
                                        .frame(width: 20, height: 20)
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(.white)
                                }
                            }
                            .padding(2)
                            .overlay(
                                Circle()
                                    .stroke(isChosen ? swatch.color : Color.clear, lineWidth: 2)
                            )
                        }
                        .buttonStyle(.plain)
                        .help(swatch.name)
                    }
                }
            }

            Divider()

            HStack {
                Spacer()
                Button("取消") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button(mode.confirmTitle) {
                    submit()
                }
                .buttonStyle(.borderedProminent)
                .tint(previewColor)
                .keyboardShortcut(.defaultAction)
                .disabled(trimmedName.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 360)
    }

    private func submit() {
        guard !trimmedName.isEmpty else { return }
        onSave(trimmedName, selectedHex)
        dismiss()
    }
}

private struct CategoryManagerSheet: View {
    let categories: [MacCategoryItem]
    let deckCountForID: (String) -> Int
    let onReorder: ([String]) -> Void
    let onAdd: (String, String) -> Void
    let onRename: (String, String, String) -> Void
    let onDelete: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var orderedCategories: [MacCategoryItem]
    @State private var showCreateSheet = false
    @State private var editingCategory: MacCategoryItem?

    init(
        categories: [MacCategoryItem],
        deckCountForID: @escaping (String) -> Int,
        onReorder: @escaping ([String]) -> Void,
        onAdd: @escaping (String, String) -> Void,
        onRename: @escaping (String, String, String) -> Void,
        onDelete: @escaping (String) -> Void
    ) {
        self.categories = categories
        self.deckCountForID = deckCountForID
        self.onReorder = onReorder
        self.onAdd = onAdd
        self.onRename = onRename
        self.onDelete = onDelete
        _orderedCategories = State(initialValue: categories)
    }

    private func moveRows(from source: IndexSet, to destination: Int) {
        orderedCategories.move(fromOffsets: source, toOffset: destination)
        onReorder(orderedCategories.map(\.id))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("管理自定义分类")
                        .font(.headline)
                    Text("拖拽调整分类顺序，或重命名与修改配色；删除分类不会删除课件文件。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    showCreateSheet = true
                } label: {
                    Label("新建分类", systemImage: "plus")
                }
                .controlSize(.small)
            }

            Divider()

            if orderedCategories.isEmpty {
                ContentUnavailableView(
                    "暂无自定义分类",
                    systemImage: "tag",
                    description: Text("点击右上角「新建分类」开始按课程或主题整理课件。")
                )
                .frame(height: 180)
            } else {
                List {
                    ForEach(orderedCategories) { cat in
                        let catColor = Color.fromHex(cat.color) ?? Brand.teal
                        HStack(spacing: 10) {
                            Image(systemName: "line.3.horizontal")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .help("上下拖拽调整顺序")

                            Circle()
                                .fill(catColor)
                                .frame(width: 10, height: 10)

                            Text(cat.name)
                                .font(.callout.weight(.medium))
                                .lineLimit(1)

                            Text("\(deckCountForID(cat.id)) 项")
                                .font(.caption2.monospacedDigit().weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(catColor.opacity(0.14), in: Capsule())
                                .foregroundStyle(catColor)

                            Spacer()

                            Button {
                                editingCategory = cat
                            } label: {
                                Image(systemName: "pencil")
                            }
                            .buttonStyle(.borderless)
                            .help("重命名 / 换色")

                            Button(role: .destructive) {
                                onDelete(cat.id)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .help("删除分类")
                        }
                        .padding(.vertical, 3)
                    }
                    .onMove(perform: moveRows)
                }
                .listStyle(.inset(alternatesRowBackgrounds: true))
                .frame(minHeight: 180, maxHeight: 300)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                )
            }

            Divider()

            HStack {
                Spacer()
                Button("完成") {
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(Brand.teal)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onChange(of: categories) { _, updated in
            orderedCategories = updated
        }
        .sheet(isPresented: $showCreateSheet) {
            CategoryEditorSheet(
                mode: .create,
                initialName: "",
                initialColor: CategorySwatch.palette[orderedCategories.count % CategorySwatch.palette.count].hex
            ) { name, color in
                onAdd(name, color)
            }
        }
        .sheet(item: $editingCategory) { cat in
            CategoryEditorSheet(
                mode: .rename,
                initialName: cat.name,
                initialColor: cat.color
            ) { name, color in
                onRename(cat.id, name, color)
            }
        }
    }
}

// MARK: - Hoverable Brand Deck Card

private struct DeckCardView: View {
    let deck: MacDeckItem
    let category: MacCategoryItem?
    let categories: [MacCategoryItem]
    let isActive: Bool
    let onOpen: (String?) -> Void
    let onAssignCategory: (String) -> Void
    let onRemove: () -> Void

    @State private var isHovered = false

    private var cardAccent: Color {
        if let hex = category?.color, let parsed = Color.fromHex(hex) {
            return parsed
        }
        return Brand.teal
    }

    @ViewBuilder
    private var cardMenuItems: some View {
        if deck.isBothRoute {
            Button {
                onOpen("ig")
            } label: {
                Label("同步开讲（IG 路线）", systemImage: "play.display")
            }
            Button {
                onOpen("al")
            } label: {
                Label("同步开讲（AL 路线）", systemImage: "play.display")
            }
        } else {
            Button {
                onOpen(nil)
            } label: {
                Label("同步开讲", systemImage: "play.display")
            }
        }

        Divider()

        Menu {
            Button {
                onAssignCategory("")
            } label: {
                if category == nil {
                    Label("未分类", systemImage: "checkmark")
                } else {
                    Text("未分类")
                }
            }

            if !categories.isEmpty {
                Divider()
                ForEach(categories) { cat in
                    Button {
                        onAssignCategory(cat.id)
                    } label: {
                        if deck.effectiveCategory == cat.id {
                            Label(cat.name, systemImage: "checkmark")
                        } else {
                            Text(cat.name)
                        }
                    }
                }
            }
        } label: {
            Label("移动到分类", systemImage: "folder.badge.gearshape")
        }

        Divider()

        Button(role: .destructive) {
            onRemove()
        } label: {
            Label("从列表移除", systemImage: "trash")
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            // Subtle active / category accent bar
            RoundedRectangle(cornerRadius: 2)
                .fill(isActive ? Brand.gold : cardAccent.opacity(isHovered ? 0.85 : 0.35))
                .frame(width: isActive ? 4 : 3)
                .padding(.vertical, 10)
                .padding(.leading, 8)

            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 6) {
                    Text(deck.code.isEmpty ? "HTML" : deck.code)
                        .font(.caption.monospaced().bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2.5)
                        .background(cardAccent.opacity(0.16), in: RoundedRectangle(cornerRadius: 6))
                        .foregroundStyle(cardAccent)

                    if let cat = category {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(cardAccent)
                                .frame(width: 5.5, height: 5.5)
                            Text(cat.name)
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2)
                        .background(cardAccent.opacity(0.12), in: Capsule())
                        .foregroundStyle(cardAccent)
                        .overlay(
                            Capsule()
                                .stroke(cardAccent.opacity(0.28), lineWidth: 0.75)
                        )
                    }

                    if deck.isAddedExternal {
                        Text("外部添加")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Brand.indigo.opacity(0.12), in: Capsule())
                            .foregroundStyle(Brand.indigo)
                            .overlay(
                                Capsule()
                                    .stroke(Brand.indigo.opacity(0.28), lineWidth: 0.75)
                            )
                    }

                    Spacer(minLength: 4)

                    if isActive {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(Brand.gold)
                                .frame(width: 6, height: 6)
                            Text("演示中")
                                .font(.caption2.bold())
                                .foregroundStyle(Brand.gold)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Brand.gold.opacity(0.14), in: Capsule())
                    }

                    Menu {
                        cardMenuItems
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 20)
                            .background(Color.primary.opacity(isHovered ? 0.07 : 0), in: RoundedRectangle(cornerRadius: 5))
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .opacity(isHovered ? 1 : 0)
                    .help("更多操作")
                }

                Text(deck.topic)
                    .font(.headline)
                    .lineLimit(2)
                    .frame(minHeight: 36, alignment: .topLeading)

                Text(deck.file)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                HStack(spacing: 7) {
                    if deck.isBothRoute {
                        Button("IG 路线") { onOpen("ig") }
                            .buttonStyle(.borderedProminent)
                            .tint(Brand.teal)
                            .controlSize(.small)
                        Button("AL 路线") { onOpen("al") }
                            .buttonStyle(.borderedProminent)
                            .tint(Brand.indigo)
                            .controlSize(.small)
                    } else {
                        Button("同步开讲") { onOpen(nil) }
                            .buttonStyle(.borderedProminent)
                            .tint(cardAccent)
                            .controlSize(.small)
                    }
                }
                .padding(.top, 2)
            }
            .padding(12)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(
                    isActive
                        ? Brand.gold.opacity(0.06)
                        : (isHovered ? Color(nsColor: .controlBackgroundColor).opacity(0.95) : Color(nsColor: .controlBackgroundColor))
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(
                    isActive
                        ? Brand.gold.opacity(0.85)
                        : (isHovered ? cardAccent.opacity(0.55) : Color.primary.opacity(0.08)),
                    lineWidth: isActive ? 1.75 : 1
                )
        )
        .shadow(
            color: Color.black.opacity(isHovered ? 0.12 : 0.04),
            radius: isHovered ? 8 : 3,
            y: isHovered ? 3 : 1
        )
        .scaleEffect(isHovered ? 1.008 : 1.0)
        .animation(.easeOut(duration: 0.16), value: isHovered)
        .onHover { hovering in
            isHovered = hovering
        }
        .contextMenu {
            cardMenuItems
        }
    }
}

// MARK: - Hoverable Brand PDF Card

private struct PDFCardView: View {
    let pdf: MacPDFItem
    let category: MacCategoryItem?
    let categories: [MacCategoryItem]
    let isActive: Bool
    let onOpen: () -> Void
    let onPreview: () -> Void
    let onPreviewAnswer: () -> Void
    let onAssignCategory: (String) -> Void
    let onRemove: () -> Void

    @State private var isHovered = false

    private var cardAccent: Color {
        if let hex = category?.color, let parsed = Color.fromHex(hex) {
            return parsed
        }
        return Brand.coral
    }

    @ViewBuilder
    private var cardMenuItems: some View {
        Button {
            onOpen()
        } label: {
            Label("同步开讲", systemImage: "ipad.and.iphone")
        }

        Button {
            onPreview()
        } label: {
            Label("用浏览器/预览打开", systemImage: "safari")
        }

        if !pdf.answerFile.isEmpty {
            Button {
                onPreviewAnswer()
            } label: {
                Label("打开答案 PDF", systemImage: "checkmark.seal")
            }
        }

        Divider()

        Menu {
            Button {
                onAssignCategory("")
            } label: {
                if category == nil {
                    Label("未分类", systemImage: "checkmark")
                } else {
                    Text("未分类")
                }
            }

            if !categories.isEmpty {
                Divider()
                ForEach(categories) { cat in
                    Button {
                        onAssignCategory(cat.id)
                    } label: {
                        if pdf.effectiveCategory == cat.id {
                            Label(cat.name, systemImage: "checkmark")
                        } else {
                            Text(cat.name)
                        }
                    }
                }
            }
        } label: {
            Label("移动到分类", systemImage: "folder.badge.gearshape")
        }

        Divider()

        Button(role: .destructive) {
            onRemove()
        } label: {
            Label("从列表移除", systemImage: "trash")
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            // Subtle active / category accent bar
            RoundedRectangle(cornerRadius: 2)
                .fill(isActive ? Brand.gold : cardAccent.opacity(isHovered ? 0.85 : 0.4))
                .frame(width: isActive ? 4 : 3)
                .padding(.vertical, 10)
                .padding(.leading, 8)

            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 5) {
                    Text(pdf.code.isEmpty ? "PDF" : "PDF · \(pdf.code)")
                        .font(.caption.monospaced().bold())
                        .padding(.horizontal, 7.5)
                        .padding(.vertical, 2.5)
                        .background(cardAccent.opacity(0.16), in: RoundedRectangle(cornerRadius: 6))
                        .foregroundStyle(cardAccent)
                        .lineLimit(1)

                    if let cat = category {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(cardAccent)
                                .frame(width: 5.5, height: 5.5)
                            Text(cat.name)
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2)
                        .background(cardAccent.opacity(0.12), in: Capsule())
                        .foregroundStyle(cardAccent)
                        .overlay(
                            Capsule()
                                .stroke(cardAccent.opacity(0.28), lineWidth: 0.75)
                        )
                    }

                    if !pdf.answerFile.isEmpty {
                        Text("含答案")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Brand.emerald.opacity(0.14), in: Capsule())
                            .foregroundStyle(Brand.emerald)
                            .overlay(
                                Capsule()
                                    .stroke(Brand.emerald.opacity(0.32), lineWidth: 0.75)
                            )
                            .lineLimit(1)
                    }

                    if pdf.isAddedExternal {
                        Image(systemName: "link")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Brand.indigo)
                            .frame(width: 19, height: 19)
                            .background(Brand.indigo.opacity(0.12), in: Circle())
                            .overlay(
                                Circle()
                                    .stroke(Brand.indigo.opacity(0.28), lineWidth: 0.75)
                            )
                            .help("外部添加")
                    }

                    Spacer(minLength: 4)

                    if isActive {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(Brand.gold)
                                .frame(width: 6, height: 6)
                            Text("演示中")
                                .font(.caption2.bold())
                                .foregroundStyle(Brand.gold)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Brand.gold.opacity(0.14), in: Capsule())
                    }

                    Menu {
                        cardMenuItems
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 20)
                            .background(Color.primary.opacity(isHovered ? 0.07 : 0), in: RoundedRectangle(cornerRadius: 5))
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .opacity(isHovered ? 1 : 0)
                    .help("更多操作")
                }

                Text(pdf.displayTitle)
                    .font(.headline)
                    .lineLimit(2)
                    .frame(minHeight: 36, alignment: .topLeading)

                Text(pdf.displayFileName)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(pdf.file)

                HStack(spacing: 7) {
                    Button("同步开讲") { onOpen() }
                        .buttonStyle(.borderedProminent)
                        .tint(cardAccent)
                        .controlSize(.small)

                    Button("预览") { onPreview() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("用默认浏览器或预览 App 打开此 PDF")
                }
                .padding(.top, 2)
            }
            .padding(12)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(
                    isActive
                        ? Brand.gold.opacity(0.06)
                        : (isHovered ? Color(nsColor: .controlBackgroundColor).opacity(0.95) : Color(nsColor: .controlBackgroundColor))
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(
                    isActive
                        ? Brand.gold.opacity(0.85)
                        : (isHovered ? cardAccent.opacity(0.55) : Color.primary.opacity(0.08)),
                    lineWidth: isActive ? 1.75 : 1
                )
        )
        .shadow(
            color: Color.black.opacity(isHovered ? 0.12 : 0.04),
            radius: isHovered ? 8 : 3,
            y: isHovered ? 3 : 1
        )
        .scaleEffect(isHovered ? 1.008 : 1.0)
        .animation(.easeOut(duration: 0.16), value: isHovered)
        .onHover { hovering in
            isHovered = hovering
        }
        .contextMenu {
            cardMenuItems
        }
    }
}
