import SwiftUI
import UniformTypeIdentifiers

/// SlidePad iPad Home Dashboard:
/// - Auto-discovers Mac SlidePad servers via Apple AWDL Peer-to-Peer Wi-Fi (`_slidepad-p2p._tcp`)
///   and LAN Bonjour (`_slidepad._tcp`) for one-tap Mac HDMI / Tencent Meeting sync
/// - Persists last Mac URL, last P2P Mac name & last local/iCloud folder bookmark seamlessly
/// - Supports fully customizable, real-time synced categories (user + AI CLI) & Dark-Mode adaptive ribbons
struct HomeView: View {
    @ObservedObject var store: PresentationStore
    @ObservedObject var bonjour: BonjourBrowser
    @ObservedObject var p2pClient: P2PTunnelClient
    @Environment(\.colorScheme) private var colorScheme

    @State private var manualAddress = ""
    @State private var searchText = ""
    @State private var selectedTab = 0 // 0 = HTML Slides, 1 = PDFs
    @State private var selectedCategory = ""
    @State private var showFolderPicker = false
    @State private var showPDFPicker = false
    @State private var isConnecting = false
    @State private var connectingP2PMacID: String?
    @State private var lastAttemptWasP2P = true
    @State private var categoryEditorMode: CategoryEditorMode?
    @State private var showCategoryManager = false
    @State private var showFallbackLANSection = true
    @State private var hasUserToggledFallbackSection = false

    private enum CategoryEditorMode: Identifiable {
        case add(defaultColor: String)
        case edit(CategoryItem)

        var id: String {
            switch self {
            case .add:
                return "add"
            case .edit(let cat):
                return "edit-\(cat.id)"
            }
        }
    }

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationTitle("SlidePad")
        } detail: {
            libraryBrowser
                .sheet(isPresented: $showCategoryManager) {
                    CategoryManagerSheet(
                        store: store,
                        categories: activeCategories,
                        totalItemCount: { cat in
                            activeDecks.filter { itemMatchesCategory($0.effectiveCategory, category: cat) }.count
                                + activePDFs.filter { itemMatchesCategory($0.effectiveCategory, category: cat) }.count
                        },
                        nextSuggestedColor: nextSuggestedCategoryColor
                    )
                }
        }
        .onAppear {
            if manualAddress.isEmpty {
                let saved = store.savedMacAddressString
                manualAddress = saved.isEmpty ? "192.168.2.1" : saved
            }
            if !hasUserToggledFallbackSection {
                let hasP2P = (store.isUsingP2PTunnel && store.connectedServerURL != nil) || !p2pClient.discoveredP2PMacs.isEmpty
                showFallbackLANSection = !hasP2P
            }
            store.restoreLastLocalFolderIfAvailable()
            p2pClient.startBrowsing()
            bonjour.start()
        }
        .onChange(of: p2pClient.discoveredP2PMacs.count) { _, newCount in
            if !hasUserToggledFallbackSection && newCount > 0 {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showFallbackLANSection = false
                }
            }
        }
        .onChange(of: store.isUsingP2PTunnel) { _, isP2P in
            if !hasUserToggledFallbackSection && isP2P && store.connectedServerURL != nil {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showFallbackLANSection = false
                }
            }
        }
        .onDisappear {
            p2pClient.stopBrowsing()
            bonjour.stop()
        }
        .onChange(of: activeCategories) { _, newCategories in
            if !selectedCategory.isEmpty,
               !newCategories.contains(where: { $0.id == selectedCategory }) {
                selectedCategory = ""
            }
        }
        .sheet(item: $categoryEditorMode) { mode in
            switch mode {
            case .add(let defaultColor):
                CategoryEditorSheet(
                    title: "新建分类",
                    confirmLabel: "添加",
                    initialName: "",
                    initialColor: defaultColor
                ) { name, color in
                    await store.addCategory(name: name, color: color)
                }
            case .edit(let cat):
                CategoryEditorSheet(
                    title: "编辑分类",
                    confirmLabel: "保存",
                    initialName: cat.name,
                    initialColor: cat.color
                ) { name, color in
                    await store.renameCategory(target: cat.id, name: name, color: color)
                }
            }
        }
        .fileImporter(
            isPresented: $showFolderPicker,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let folder = urls.first {
                Task {
                    await store.loadLocalFolder(folder)
                }
            }
        }
        .fileImporter(
            isPresented: $showPDFPicker,
            allowedContentTypes: [.pdf],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let pdf = urls.first {
                store.openStandalonePDF(url: pdf)
            }
        }
    }

    // MARK: - Left Connection & Source Sidebar

    private var anyConnecting: Bool {
        isConnecting || store.isConnectingP2P
    }

    private var sidebar: some View {
        List {
            Section {
                if p2pClient.discoveredP2PMacs.isEmpty {
                    HStack(spacing: 10) {
                        ProgressView()
                            .tint(Color(hex: "#17B3A3"))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("正在搜索附近的 SlidePad Mac…")
                                .font(.caption.bold())
                                .foregroundColor(.primary)
                            Text("AirDrop 同款直连，无需关闭校园网 Wi-Fi")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                } else {
                    ForEach(p2pClient.discoveredP2PMacs) { mac in
                        let isThisP2PConnected = store.isUsingP2PTunnel
                            && store.connectedServerURL != nil
                            && p2pClient.activeP2PName == mac.name
                        let isThisConnecting = (connectingP2PMacID == mac.id)
                            || (store.isConnectingP2P && !isThisP2PConnected && connectingP2PMacID == nil)

                        Button {
                            connectP2P(to: mac)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "dot.radiowaves.left.and.right")
                                    .font(.title3)
                                    .foregroundColor(Color(hex: "#17B3A3"))
                                    .frame(width: 26)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(mac.name)
                                        .font(.subheadline.bold())
                                        .foregroundColor(.primary)
                                        .lineLimit(1)
                                    Text(isThisP2PConnected ? "已建立 AWDL 点对点直连" : "跳过路由器隔离 · 双端保持联网")
                                        .font(.caption2)
                                        .foregroundColor(isThisP2PConnected ? Color(hex: "#17B3A3") : .secondary)
                                }

                                Spacer()

                                if isThisConnecting {
                                    ProgressView()
                                        .controlSize(.small)
                                } else if isThisP2PConnected {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundColor(Color(hex: "#17B3A3"))
                                } else {
                                    Text("点对点直连")
                                        .font(.caption.bold())
                                        .padding(.horizontal, 11)
                                        .padding(.vertical, 5)
                                        .background(Color(hex: "#17B3A3"), in: Capsule())
                                        .foregroundColor(.white)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                        .disabled(anyConnecting)
                    }
                }

                if store.isUsingP2PTunnel && store.connectedServerURL != nil {
                    connectedMacStatusRows
                }

                if lastAttemptWasP2P, let err = store.connectionError {
                    Label(err, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundColor(Color(hex: "#F0655B"))
                }
            } header: {
                Text("点对点直连 Mac（无视学校 Wi-Fi 隔离）")
            }

            Section {
                DisclosureGroup(
                    isExpanded: Binding(
                        get: { showFallbackLANSection },
                        set: { next in
                            hasUserToggledFallbackSection = true
                            withAnimation(.easeInOut(duration: 0.2)) {
                                showFallbackLANSection = next
                            }
                        }
                    )
                ) {
                    if bonjour.discoveredMacs.isEmpty {
                        HStack(spacing: 8) {
                            ProgressView()
                                .tint(Color(hex: "#17B3A3"))
                            Text("正在搜索局域网内的 SlidePad Mac…")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    } else {
                        ForEach(bonjour.discoveredMacs) { mac in
                            Button {
                                if let url = mac.baseURL {
                                    connect(to: url, displayName: mac.name)
                                }
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(mac.name)
                                            .font(.subheadline.bold())
                                            .foregroundColor(.primary)
                                        Text("\(mac.host):\(mac.port)")
                                            .font(.caption.monospaced())
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    if isConnecting && store.connectedServerURL != mac.baseURL {
                                        ProgressView()
                                            .controlSize(.small)
                                    } else if let url = mac.baseURL, !store.isUsingP2PTunnel, store.connectedServerURL == url {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundColor(Color(hex: "#17B3A3"))
                                    } else {
                                        Text("连接")
                                            .font(.caption.bold())
                                            .padding(.horizontal, 11)
                                            .padding(.vertical, 5)
                                            .background(Color(hex: "#17B3A3"), in: Capsule())
                                            .foregroundColor(.white)
                                    }
                                }
                            }
                            .disabled(anyConnecting)
                        }
                    }

                    HStack {
                        TextField("Mac IP:端口（USB 为 192.168.2.1）", text: $manualAddress)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.caption.monospaced())
                        if anyConnecting && !lastAttemptWasP2P {
                            ProgressView()
                                .controlSize(.small)
                                .padding(.horizontal, 8)
                        } else {
                            Button("连接") {
                                let clean = manualAddress.trimmingCharacters(in: .whitespacesAndNewlines)
                                let str = clean.hasPrefix("http") ? clean : (clean.contains(":") ? "http://\(clean)" : "http://\(clean):8765")
                                if let url = URL(string: str) {
                                    connect(to: url, displayName: clean)
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(Color(hex: "#17B3A3"))
                            .disabled(anyConnecting)
                        }
                    }

                    if !store.isUsingP2PTunnel && store.connectedServerURL != nil {
                        connectedMacStatusRows
                    }

                    if !lastAttemptWasP2P, let err = store.connectionError {
                        Label(err, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundColor(Color(hex: "#F0655B"))
                    }
                } label: {
                    HStack(spacing: 8) {
                        Label("局域网 / USB 备用连接", systemImage: "wifi")
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(.primary)
                        if !store.isUsingP2PTunnel && store.connectedServerURL != nil {
                            Spacer()
                            Text("已连")
                                .font(.caption2.bold())
                                .foregroundColor(Color(hex: "#17B3A3"))
                        }
                    }
                }
            }

            Section("iPad 独立投屏 / AirPlay 演示") {
                Button {
                    showFolderPicker = true
                } label: {
                    HStack {
                        Label(
                            store.localFolderURL == nil
                                ? "打开本地 / iCloud 课件目录"
                                : "已载入：\(store.localFolderURL!.lastPathComponent)",
                            systemImage: "folder.badge.plus"
                        )
                        Spacer()
                        if store.isLoadingLocalFolder {
                            ProgressView().controlSize(.small)
                        }
                    }
                }

                Button {
                    showPDFPicker = true
                } label: {
                    Label("直接打开任意 PDF 文档（原生笔迹标注）", systemImage: "doc.richtext")
                }

                if store.hasExternalDisplay {
                    Label("外接 4K 显示器 / AirPlay 已连接", systemImage: "display")
                        .foregroundColor(Color(hex: "#17B3A3"))
                        .font(.caption.bold())
                }
            }
        }
    }

    @ViewBuilder
    private var connectedMacStatusRows: some View {
        HStack {
            Text("Mac 投屏大屏端")
                .font(.caption)
                .foregroundColor(.secondary)
            Spacer()
            Text(store.syncClients.stage > 0 ? "已就绪" : "请在 SlidePad Mac 打开大屏")
                .font(.caption.bold())
                .foregroundColor(store.syncClients.stage > 0 ? Color(hex: "#17B3A3") : Color(hex: "#F2B53C"))
        }

        Button("断开连接", role: .destructive) {
            store.disconnectMac()
        }
        .font(.subheadline)
    }

    // MARK: - Right Library Browser

    private var libraryBrowser: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                HStack(spacing: 12) {
                    Picker("", selection: $selectedTab) {
                        Text("HTML 课件 (\(activeDecks.count))").tag(0)
                        Text("PDF 文档 (\(activePDFs.count))").tag(1)
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 320)

                    Spacer()

                    if store.connectedServerURL != nil {
                        Label(
                            store.isUsingP2PTunnel ? "点对点直连 (AWDL)" : "局域网同步 Mac",
                            systemImage: store.isUsingP2PTunnel ? "dot.radiowaves.left.and.right" : "wifi"
                        )
                        .font(.caption.bold())
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color(hex: "#17B3A3").opacity(colorScheme == .dark ? 0.24 : 0.16), in: Capsule())
                        .foregroundColor(colorScheme == .dark ? Color(hex: "#5EEAD4") : Color(hex: "#0F766E"))
                    }
                }
                .padding(.horizontal)

                if isUsingRemote || !activeCategories.isEmpty {
                    categoryBar
                }
            }
            .padding(.top, 12)
            .padding(.bottom, 10)

            Divider()

            libraryContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .overlay(alignment: .bottom) {
            if let message = store.statusToastMessage {
                Text(message)
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .background(Color.black.opacity(0.78), in: Capsule())
                    .padding(.bottom, 22)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .allowsHitTesting(false)
            }
        }
        .searchable(text: $searchText, prompt: "搜索课件标题、编号或文件名…")
        .navigationTitle(isUsingRemote ? "SlidePad Mac 同步库" : "本地 / iCloud 课件库")
    }

    private var categoryBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                allCategoryPill

                ForEach(Array(activeCategories.enumerated()), id: \.element.id) { index, cat in
                    customCategoryPill(cat, index: index)
                }

                if isUsingRemote {
                    Button {
                        categoryEditorMode = .add(defaultColor: nextSuggestedCategoryColor())
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "plus")
                                .font(.caption.bold())
                            Text("分类")
                                .font(.subheadline.weight(.medium))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(
                            Color(hex: "#17B3A3").opacity(colorScheme == .dark ? 0.20 : 0.12),
                            in: Capsule()
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(
                                    Color(hex: "#17B3A3").opacity(0.45),
                                    style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                                )
                        )
                        .foregroundColor(colorScheme == .dark ? Color(hex: "#5EEAD4") : Color(hex: "#0F766E"))
                    }
                    .buttonStyle(.plain)

                    if !activeCategories.isEmpty {
                        Button {
                            showCategoryManager = true
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "slider.horizontal.3")
                                    .font(.caption)
                                Text("管理")
                                    .font(.subheadline.weight(.medium))
                            }
                            .padding(.horizontal, 11)
                            .padding(.vertical, 7)
                            .background(Color(uiColor: .secondarySystemGroupedBackground), in: Capsule())
                            .overlay(Capsule().stroke(Color.primary.opacity(0.10), lineWidth: 1))
                            .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 2)
        }
    }

    private var allCategoryPill: some View {
        let isSelected = selectedCategory.isEmpty
        let totalCount = selectedTab == 0 ? activeDecks.count : activePDFs.count
        let teal = Color(hex: "#17B3A3")

        return Button {
            withAnimation(.easeInOut(duration: 0.16)) {
                selectedCategory = ""
            }
        } label: {
            HStack(spacing: 6) {
                Text("全部")
                    .font(.subheadline.weight(isSelected ? .semibold : .medium))
                Text("\(totalCount)")
                    .font(.caption2.monospacedDigit().bold())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        isSelected ? Color.white.opacity(0.24) : Color.primary.opacity(0.08),
                        in: Capsule()
                    )
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 7)
            .background(
                isSelected ? teal : Color(uiColor: .secondarySystemGroupedBackground),
                in: Capsule()
            )
            .overlay(
                Capsule().stroke(
                    isSelected ? teal : Color.primary.opacity(0.10),
                    lineWidth: 1
                )
            )
            .foregroundColor(isSelected ? .white : .primary)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func customCategoryPill(_ cat: CategoryItem, index: Int) -> some View {
        let isSelected = (selectedCategory == cat.id)
        let catColor = Color(hex: cat.color)
        let count = activeTabItemCount(for: cat)
        let selectedFG = contrastTextColor(onHex: cat.color)

        let pill = Button {
            withAnimation(.easeInOut(duration: 0.16)) {
                selectedCategory = cat.id
            }
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(isSelected ? selectedFG.opacity(0.92) : catColor)
                    .frame(width: 8, height: 8)
                Text(cat.name)
                    .font(.subheadline.weight(isSelected ? .semibold : .medium))
                    .lineLimit(1)
                Text("\(count)")
                    .font(.caption2.monospacedDigit().bold())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        isSelected ? selectedFG.opacity(0.18) : Color.primary.opacity(0.08),
                        in: Capsule()
                    )
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 7)
            .background(
                isSelected ? catColor : Color(uiColor: .secondarySystemGroupedBackground),
                in: Capsule()
            )
            .overlay(
                Capsule().stroke(
                    isSelected ? catColor : catColor.opacity(colorScheme == .dark ? 0.35 : 0.25),
                    lineWidth: 1
                )
            )
            .foregroundColor(isSelected ? selectedFG : .primary)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)

        if isUsingRemote {
            pill.contextMenu {
                Button {
                    categoryEditorMode = .edit(cat)
                } label: {
                    Label("重命名 / 换色", systemImage: "pencil")
                }

                if index > 0 {
                    Button {
                        moveCategory(at: index, offset: -1)
                    } label: {
                        Label("左移", systemImage: "arrow.left")
                    }
                }

                if index < activeCategories.count - 1 {
                    Button {
                        moveCategory(at: index, offset: 1)
                    } label: {
                        Label("右移", systemImage: "arrow.right")
                    }
                }

                Divider()

                Button(role: .destructive) {
                    Task {
                        await store.removeCategory(target: cat.id)
                    }
                } label: {
                    Label("删除分类", systemImage: "trash")
                }
            }
        } else {
            pill
        }
    }

    @ViewBuilder
    private var libraryContent: some View {
        if activeDecks.isEmpty && activePDFs.isEmpty {
            if isUsingRemote {
                ContentUnavailableView(
                    "课件库已清空",
                    systemImage: "tray",
                    description: Text("在 Mac 上点击「+ 添加文件」，或直接让 AI 使用 slidepad add 添加课件与分类，iPad 会实时同步。")
                )
            } else if store.localFolderURL != nil {
                ContentUnavailableView(
                    "当前目录暂无课件",
                    systemImage: "folder",
                    description: Text("所选目录中未找到 HTML 课件或 PDF 文件，请在左侧切换其他目录或直接打开单个 PDF。")
                )
            } else {
                ContentUnavailableView(
                    "请先连接 SlidePad Mac 或选择本地目录",
                    systemImage: "ipad.landscape",
                    description: Text("在 Mac 上打开 SlidePad Mac 应用后，左侧会自动发现你的 Mac；或直接点左侧打开本地 / iCloud 课件目录或 PDF 文档。")
                )
            }
        } else if selectedTab == 0 {
            if filteredDecks.isEmpty {
                emptyFilteredView(isPDF: false)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 270), spacing: 14)], spacing: 14) {
                        ForEach(filteredDecks) { deck in
                            deckCard(deck)
                        }
                    }
                    .padding()
                }
            }
        } else {
            if filteredPDFs.isEmpty {
                emptyFilteredView(isPDF: true)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 270), spacing: 14)], spacing: 14) {
                        ForEach(filteredPDFs) { pdf in
                            pdfCard(pdf)
                        }
                    }
                    .padding()
                }
            }
        }
    }

    @ViewBuilder
    private func emptyFilteredView(isPDF: Bool) -> some View {
        if !searchText.isEmpty {
            ContentUnavailableView.search(text: searchText)
        } else if !selectedCategory.isEmpty {
            let otherTabCount = isPDF
                ? activeDecks.filter { itemMatchesSelectedCategory($0.effectiveCategory) }.count
                : activePDFs.filter { itemMatchesSelectedCategory($0.effectiveCategory) }.count

            ContentUnavailableView {
                Label(isPDF ? "当前分类暂无 PDF 文档" : "当前分类暂无 HTML 课件", systemImage: "tag")
            } description: {
                if otherTabCount > 0 {
                    Text(isPDF
                        ? "此分类下有 \(otherTabCount) 份 HTML 课件，可一键切换查看。"
                        : "此分类下有 \(otherTabCount) 份 PDF 文档，可一键切换查看。")
                } else {
                    Text("可在「全部」中长按卡片将其移动到此分类，或在 Mac / AI 端添加到此分类。")
                }
            } actions: {
                if otherTabCount > 0 {
                    Button(isPDF ? "切换到 HTML 课件 (\(otherTabCount))" : "切换到 PDF 文档 (\(otherTabCount))") {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            selectedTab = isPDF ? 0 : 1
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(hex: "#17B3A3"))

                    Button("查看全部") {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            selectedCategory = ""
                        }
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button("查看全部") {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            selectedCategory = ""
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(hex: "#17B3A3"))
                }
            }
        } else {
            let otherCount = isPDF ? activeDecks.count : activePDFs.count
            ContentUnavailableView {
                Label(isPDF ? "暂无 PDF 文档" : "暂无 HTML 课件", systemImage: isPDF ? "doc.richtext" : "doc.text")
            } description: {
                Text(isPDF ? "切换到「HTML 课件」标签，或在 Mac 端添加 PDF 文件。" : "切换到「PDF 文档」标签，或在 Mac 端添加 HTML 课件。")
            } actions: {
                if otherCount > 0 {
                    Button(isPDF ? "切换到 HTML 课件 (\(otherCount))" : "切换到 PDF 文档 (\(otherCount))") {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            selectedTab = isPDF ? 0 : 1
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(hex: "#17B3A3"))
                }
            }
        }
    }

    // MARK: - Data Helpers

    private var isUsingRemote: Bool { store.serverInfo != nil }
    private var activeCategories: [CategoryItem] { store.serverInfo?.categories ?? [] }
    private var activeDecks: [DeckItem] { store.serverInfo?.decks ?? store.localDecks }
    private var activePDFs: [PDFExamItem] { store.serverInfo?.pdfs ?? store.localPDFs }

    private func resolvedCategory(for effectiveCategory: String) -> CategoryItem? {
        guard !effectiveCategory.isEmpty else { return nil }
        return activeCategories.first(where: {
            $0.id == effectiveCategory
                || $0.id.caseInsensitiveCompare(effectiveCategory) == .orderedSame
                || $0.name.caseInsensitiveCompare(effectiveCategory) == .orderedSame
        })
    }

    private func itemMatchesCategory(_ effectiveCategory: String, category: CategoryItem) -> Bool {
        guard !effectiveCategory.isEmpty else { return false }
        return effectiveCategory == category.id
            || effectiveCategory.caseInsensitiveCompare(category.id) == .orderedSame
            || effectiveCategory.caseInsensitiveCompare(category.name) == .orderedSame
    }

    private func itemMatchesSelectedCategory(_ effectiveCategory: String) -> Bool {
        guard !selectedCategory.isEmpty else { return true }
        if let cat = activeCategories.first(where: { $0.id == selectedCategory }) {
            return itemMatchesCategory(effectiveCategory, category: cat)
        }
        return effectiveCategory == selectedCategory
    }

    private func activeTabItemCount(for category: CategoryItem) -> Int {
        if selectedTab == 0 {
            return activeDecks.filter { itemMatchesCategory($0.effectiveCategory, category: category) }.count
        }
        return activePDFs.filter { itemMatchesCategory($0.effectiveCategory, category: category) }.count
    }

    private var filteredDecks: [DeckItem] {
        activeDecks.filter { d in
            guard itemMatchesSelectedCategory(d.effectiveCategory) else { return false }
            guard !searchText.isEmpty else { return true }
            let q = searchText.lowercased()
            let catName = resolvedCategory(for: d.effectiveCategory)?.name.lowercased() ?? ""
            return d.code.lowercased().contains(q)
                || d.topic.lowercased().contains(q)
                || d.file.lowercased().contains(q)
                || catName.contains(q)
        }
    }

    private var filteredPDFs: [PDFExamItem] {
        activePDFs.filter { p in
            guard itemMatchesSelectedCategory(p.effectiveCategory) else { return false }
            guard !searchText.isEmpty else { return true }
            let q = searchText.lowercased()
            let catName = resolvedCategory(for: p.effectiveCategory)?.name.lowercased() ?? ""
            return p.code.lowercased().contains(q)
                || p.topic.lowercased().contains(q)
                || p.file.lowercased().contains(q)
                || catName.contains(q)
        }
    }

    private func nextSuggestedCategoryColor() -> String {
        let used = Set(activeCategories.map { $0.color.uppercased() })
        if let fresh = CategoryItem.defaultPalette.first(where: { !used.contains($0.uppercased()) }) {
            return fresh
        }
        return CategoryItem.defaultPalette[activeCategories.count % CategoryItem.defaultPalette.count]
    }

    private func moveCategory(at index: Int, offset: Int) {
        let targetIndex = index + offset
        guard index >= 0, index < activeCategories.count,
              targetIndex >= 0, targetIndex < activeCategories.count else { return }
        var ids = activeCategories.map(\.id)
        let moved = ids.remove(at: index)
        ids.insert(moved, at: targetIndex)
        Task {
            await store.reorderCategories(ids: ids)
        }
    }

    // MARK: - Cards

    @ViewBuilder
    private func deckCard(_ deck: DeckItem) -> some View {
        let category = resolvedCategory(for: deck.effectiveCategory)
        let accentHex = category?.color ?? "#17B3A3"
        let accentColor = Color(hex: accentHex)
        let badgeFG = adaptiveBadgeForeground(forHex: accentHex)

        let cardBody = HStack(spacing: 0) {
            RoundedRectangle(cornerRadius: 2)
                .fill(accentColor)
                .frame(width: 4)
                .padding(.vertical, 10)

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Text(deck.code.isEmpty ? "HTML" : deck.code)
                        .font(.caption.monospaced().bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(accentColor.opacity(colorScheme == .dark ? 0.24 : 0.16), in: RoundedRectangle(cornerRadius: 6))
                        .foregroundColor(badgeFG)

                    if let category {
                        categoryBadge(category, accentColor: accentColor, foreground: badgeFG)
                    }

                    if deck.source == "added" {
                        externalAddedBadge
                    }

                    Spacer()
                }

                Text(deck.topic)
                    .font(.headline)
                    .foregroundColor(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                HStack(spacing: 8) {
                    if deck.isBothRoute {
                        Button("IG 路线") {
                            isUsingRemote ? store.openRemoteDeck(deck, audience: "ig") : store.openLocalDeck(deck, audience: "ig")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Color(hex: "#17B3A3"))

                        Button("AL 路线") {
                            isUsingRemote ? store.openRemoteDeck(deck, audience: "al") : store.openLocalDeck(deck, audience: "al")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Color(hex: "#6366F1"))
                    } else {
                        Label("开始讲课", systemImage: "play.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(Color(hex: "#17B3A3"), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.primary.opacity(0.08), lineWidth: 1))
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

        if deck.isBothRoute {
            if isUsingRemote {
                cardBody.contextMenu {
                    libraryItemContextMenu(file: deck.file, effectiveCategory: deck.effectiveCategory)
                }
            } else {
                cardBody
            }
        } else {
            let tappableCard = Button {
                isUsingRemote ? store.openRemoteDeck(deck, audience: nil) : store.openLocalDeck(deck, audience: nil)
            } label: {
                cardBody
            }
            .buttonStyle(.plain)

            if isUsingRemote {
                tappableCard.contextMenu {
                    libraryItemContextMenu(file: deck.file, effectiveCategory: deck.effectiveCategory)
                }
            } else {
                tappableCard
            }
        }
    }

    @ViewBuilder
    private func pdfCard(_ pdf: PDFExamItem) -> some View {
        let category = resolvedCategory(for: pdf.effectiveCategory)
        let accentHex = category?.color ?? "#17B3A3"
        let accentColor = Color(hex: accentHex)
        let badgeFG = adaptiveBadgeForeground(forHex: accentHex)
        let coral = Color(hex: "#F0655B")
        let gold = Color(hex: "#F2B53C")
        let ansFG = colorScheme == .dark ? Color(hex: "#FDE68A") : Color(hex: "#9A6700")

        let cardBody = HStack(spacing: 0) {
            RoundedRectangle(cornerRadius: 2)
                .fill(accentColor)
                .frame(width: 4)
                .padding(.vertical, 10)

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Text(pdf.code.isEmpty ? "PDF" : pdf.code)
                        .font(.caption.monospaced().bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(accentColor.opacity(colorScheme == .dark ? 0.24 : 0.16), in: RoundedRectangle(cornerRadius: 6))
                        .foregroundColor(badgeFG)

                    if let category {
                        categoryBadge(category, accentColor: accentColor, foreground: badgeFG)
                    }

                    if pdf.source == "added" {
                        externalAddedBadge
                    }

                    if pdf.hasAnswer {
                        Label("含私密答案", systemImage: "eye.slash.fill")
                            .font(.caption2.bold())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(gold.opacity(colorScheme == .dark ? 0.24 : 0.18), in: Capsule())
                            .foregroundColor(ansFG)
                    }
                    Spacer()
                }

                Text(pdf.topic)
                    .font(.headline)
                    .foregroundColor(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                Label("打开 PDF 讲解", systemImage: "doc.richtext")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(coral, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.primary.opacity(0.08), lineWidth: 1))
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

        let tappableCard = Button {
            isUsingRemote ? store.openRemotePDF(pdf) : store.openLocalPDF(pdf)
        } label: {
            cardBody
        }
        .buttonStyle(.plain)

        if isUsingRemote {
            tappableCard.contextMenu {
                libraryItemContextMenu(file: pdf.file, effectiveCategory: pdf.effectiveCategory)
            }
        } else {
            tappableCard
        }
    }

    private func categoryBadge(_ category: CategoryItem, accentColor: Color, foreground: Color) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(accentColor)
                .frame(width: 6, height: 6)
            Text(category.name)
                .font(.caption2.bold())
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(accentColor.opacity(colorScheme == .dark ? 0.22 : 0.14), in: Capsule())
        .foregroundColor(foreground)
    }

    @ViewBuilder
    private func libraryItemContextMenu(file: String, effectiveCategory: String) -> some View {
        let currentCat = resolvedCategory(for: effectiveCategory)

        Menu {
            Button {
                Task {
                    await store.assignCategory(target: file, category: "")
                }
            } label: {
                if currentCat == nil {
                    Label("未分类", systemImage: "checkmark")
                } else {
                    Text("未分类")
                }
            }

            if !activeCategories.isEmpty {
                Divider()
                ForEach(activeCategories) { cat in
                    Button {
                        Task {
                            await store.assignCategory(target: file, category: cat.id)
                        }
                    } label: {
                        if currentCat?.id == cat.id {
                            Label(cat.name, systemImage: "checkmark")
                        } else {
                            Text(cat.name)
                        }
                    }
                }
            }
        } label: {
            Label("移动到分类", systemImage: "folder")
        }

        Divider()

        Button(role: .destructive) {
            Task {
                await store.removeLibraryItem(target: file)
            }
        } label: {
            Label("从列表移除", systemImage: "trash")
        }
    }

    private var externalAddedBadge: some View {
        Text("外部添加")
            .font(.caption2.bold())
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Color(hex: "#17B3A3").opacity(colorScheme == .dark ? 0.24 : 0.16), in: Capsule())
            .foregroundColor(colorScheme == .dark ? Color(hex: "#5EEAD4") : Color(hex: "#0F766E"))
    }

    // MARK: - Adaptive Color Contrast Helpers

    private func adaptiveBadgeForeground(forHex hex: String) -> Color {
        switch hex.uppercased() {
        case "#17B3A3":
            return colorScheme == .dark ? Color(hex: "#5EEAD4") : Color(hex: "#0F766E")
        case "#F2B53C", "#F59E0B":
            return colorScheme == .dark ? Color(hex: "#FDE68A") : Color(hex: "#9A6700")
        case "#6366F1":
            return colorScheme == .dark ? Color(hex: "#A5B4FC") : Color(hex: "#4338CA")
        case "#F0655B":
            return colorScheme == .dark ? Color(hex: "#FCA5A5") : Color(hex: "#B91C1C")
        case "#10B981":
            return colorScheme == .dark ? Color(hex: "#6EE7B7") : Color(hex: "#047857")
        case "#EC4899":
            return colorScheme == .dark ? Color(hex: "#F9A8D4") : Color(hex: "#BE185D")
        case "#0EA5E9":
            return colorScheme == .dark ? Color(hex: "#7DD3FC") : Color(hex: "#0369A1")
        case "#8B5CF6":
            return colorScheme == .dark ? Color(hex: "#C4B5FD") : Color(hex: "#6D28D9")
        default:
            let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
            var int: UInt64 = 0
            guard cleaned.count == 6, Scanner(string: cleaned).scanHexInt64(&int) else {
                return colorScheme == .dark ? .white : Color(hex: "#151B3C")
            }
            let r = Double((int >> 16) & 0xFF) / 255.0
            let g = Double((int >> 8) & 0xFF) / 255.0
            let b = Double(int & 0xFF) / 255.0
            if colorScheme == .dark {
                // Blend toward white for accessible dark-mode foreground contrast
                return Color(red: min(1.0, r * 0.55 + 0.45), green: min(1.0, g * 0.55 + 0.45), blue: min(1.0, b * 0.55 + 0.45))
            } else {
                // Deepen toward dark ink for accessible light-mode foreground contrast
                return Color(red: r * 0.62, green: g * 0.62, blue: b * 0.62)
            }
        }
    }

    private func contrastTextColor(onHex hex: String) -> Color {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        guard cleaned.count == 6, Scanner(string: cleaned).scanHexInt64(&int) else {
            return .white
        }
        let r = Double((int >> 16) & 0xFF) / 255.0
        let g = Double((int >> 8) & 0xFF) / 255.0
        let b = Double(int & 0xFF) / 255.0
        let luminance = 0.299 * r + 0.587 * g + 0.114 * b
        return luminance > 0.72 ? Color(hex: "#151B3C") : .white
    }

    // MARK: - Connection Actions

    private func connectP2P(to mac: DiscoveredP2PMac) {
        lastAttemptWasP2P = true
        connectingP2PMacID = mac.id
        isConnecting = true
        Task {
            await store.connectToP2PMac(mac)
            connectingP2PMacID = nil
            isConnecting = false
        }
    }

    private func connect(to url: URL, displayName: String? = nil) {
        lastAttemptWasP2P = false
        isConnecting = true
        Task {
            await store.connectToMac(baseURL: url, displayName: displayName)
            isConnecting = false
        }
    }
}

// MARK: - Category Add / Edit Sheet

private struct CategoryEditorSheet: View {
    @Environment(\.dismiss) private var dismiss

    let title: String
    let confirmLabel: String
    let onSave: (String, String) async -> Void

    @State private var name: String
    @State private var selectedColor: String
    @State private var isSubmitting = false
    @FocusState private var nameFieldFocused: Bool

    init(
        title: String,
        confirmLabel: String,
        initialName: String,
        initialColor: String,
        onSave: @escaping (String, String) async -> Void
    ) {
        self.title = title
        self.confirmLabel = confirmLabel
        self.onSave = onSave
        _name = State(initialValue: initialName)
        _selectedColor = State(initialValue: initialColor.isEmpty ? CategoryItem.defaultPalette[0] : initialColor)
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("分类名称") {
                    TextField("例如：数学、物理、英语演讲…", text: $name)
                        .focused($nameFieldFocused)
                        .submitLabel(.done)
                        .onSubmit {
                            submitIfValid()
                        }
                }

                Section("标签颜色") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: 4), spacing: 14) {
                        ForEach(CategoryItem.defaultPalette, id: \.self) { hex in
                            let isSelected = (selectedColor.uppercased() == hex.uppercased())
                            Button {
                                selectedColor = hex
                            } label: {
                                ZStack {
                                    Circle()
                                        .fill(Color(hex: hex))
                                        .frame(width: 40, height: 40)
                                    if isSelected {
                                        Circle()
                                            .stroke(Color.primary, lineWidth: 2.5)
                                            .frame(width: 48, height: 48)
                                        Image(systemName: "checkmark")
                                            .font(.caption.bold())
                                            .foregroundColor(.white)
                                    }
                                }
                                .frame(height: 50)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 6)
                }

                Section("预览") {
                    HStack {
                        Spacer()
                        HStack(spacing: 6) {
                            Circle()
                                .fill(Color(hex: selectedColor))
                                .frame(width: 8, height: 8)
                            Text(trimmedName.isEmpty ? "新建分类" : trimmedName)
                                .font(.subheadline.weight(.semibold))
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Color(hex: selectedColor).opacity(0.16), in: Capsule())
                        .overlay(Capsule().stroke(Color(hex: selectedColor).opacity(0.45), lineWidth: 1))
                        Spacer()
                    }
                    .padding(.vertical, 4)
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(confirmLabel) {
                        submitIfValid()
                    }
                    .disabled(trimmedName.isEmpty || isSubmitting)
                }
            }
            .onAppear {
                nameFieldFocused = true
            }
        }
    }

    private func submitIfValid() {
        let finalName = trimmedName
        guard !finalName.isEmpty, !isSubmitting else { return }
        isSubmitting = true
        Task {
            await onSave(finalName, selectedColor)
            isSubmitting = false
            dismiss()
        }
    }
}

// MARK: - Category Manager Sheet

private struct CategoryManagerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: PresentationStore

    let categories: [CategoryItem]
    let totalItemCount: (CategoryItem) -> Int
    let nextSuggestedColor: () -> String

    @State private var orderedCategories: [CategoryItem] = []
    @State private var editorMode: EditorMode?

    private enum EditorMode: Identifiable {
        case add(defaultColor: String)
        case edit(CategoryItem)

        var id: String {
            switch self {
            case .add:
                return "add"
            case .edit(let cat):
                return "edit-\(cat.id)"
            }
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if orderedCategories.isEmpty {
                    ContentUnavailableView(
                        "暂无自定义分类",
                        systemImage: "tag",
                        description: Text("点击右上角「+」新建分类，或在 Mac / AI 端直接创建分类。")
                    )
                } else {
                    Section {
                        ForEach(orderedCategories) { cat in
                            HStack(spacing: 12) {
                                Circle()
                                    .fill(Color(hex: cat.color))
                                    .frame(width: 14, height: 14)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(cat.name)
                                        .font(.body.weight(.medium))
                                    Text("\(totalItemCount(cat)) 个课件")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }

                                Spacer()

                                Button {
                                    editorMode = .edit(cat)
                                } label: {
                                    Image(systemName: "pencil")
                                        .font(.subheadline)
                                        .padding(6)
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                        .onMove(perform: handleMove)
                        .onDelete(perform: handleDelete)
                    } footer: {
                        Text("拖动右侧手柄可调整分类排序；删除分类不会删除任何课件文件，原课件将保留在「全部」列表中。")
                    }
                }
            }
            .navigationTitle("管理分类")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    EditButton()
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        editorMode = .add(defaultColor: nextSuggestedColor())
                    } label: {
                        Image(systemName: "plus")
                    }
                    Button("完成") {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .onAppear {
                orderedCategories = categories
            }
            .onChange(of: store.serverInfo?.categories ?? []) { _, updated in
                orderedCategories = updated
            }
            .sheet(item: $editorMode) { mode in
                switch mode {
                case .add(let defaultColor):
                    CategoryEditorSheet(
                        title: "新建分类",
                        confirmLabel: "添加",
                        initialName: "",
                        initialColor: defaultColor
                    ) { name, color in
                        await store.addCategory(name: name, color: color)
                    }
                case .edit(let cat):
                    CategoryEditorSheet(
                        title: "编辑分类",
                        confirmLabel: "保存",
                        initialName: cat.name,
                        initialColor: cat.color
                    ) { name, color in
                        await store.renameCategory(target: cat.id, name: name, color: color)
                    }
                }
            }
        }
    }

    private func handleMove(from source: IndexSet, to destination: Int) {
        orderedCategories.move(fromOffsets: source, toOffset: destination)
        let ids = orderedCategories.map(\.id)
        Task {
            await store.reorderCategories(ids: ids)
        }
    }

    private func handleDelete(at offsets: IndexSet) {
        let targets = offsets.compactMap { idx -> String? in
            guard idx >= 0, idx < orderedCategories.count else { return nil }
            return orderedCategories[idx].id
        }
        orderedCategories.remove(atOffsets: offsets)
        Task {
            for id in targets {
                await store.removeCategory(target: id)
            }
        }
    }
}
