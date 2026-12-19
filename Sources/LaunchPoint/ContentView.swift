import SwiftUI
import AppKit
import ImageIO
import QuartzCore
import UniformTypeIdentifiers

/// 使用 AppKit 视觉效果承载窗口级毛玻璃，避免 SwiftUI material 被透明窗口裁剪。
private struct VisualEffectBackground: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
        nsView.state = .active
    }
}

/// 高频拖动坐标与主网格状态分离。只有承载浮动图标的子视图观察这个对象，
/// 指针移动不会让整个 ContentView 重新求值。
private final class DragPoint: ObservableObject {
    @Published var location: CGPoint = .zero
}

private final class DragCoordinates {
    var paging: CGPoint = .zero
    var scrolling: CGPoint = .zero
    var panel: CGPoint = .zero
}

private struct DragFloat<Content: View>: View {
    @ObservedObject var point: DragPoint
    let grab: CGSize
    var origin: CGPoint = .zero
    @ViewBuilder let content: Content

    var body: some View {
        content
            .position(x: point.location.x - origin.x - grab.width,
                      y: point.location.y - origin.y - grab.height)
            .transaction { $0.disablesAnimations = true; $0.animation = nil }
            .allowsHitTesting(false)
    }
}

/// 把设置面板的位置状态隔离在覆盖层内部。拖动标题栏时只重绘浮层，底下的
/// 应用网格不会跟着每个鼠标事件重新求值。
private final class SettingsPanelContainerView: NSView {
    private var hostingView: NSHostingView<SettingsPanel>?

    func install(_ rootView: SettingsPanel) {
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.sizingOptions = []
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        hostingView.wantsLayer = true
        addSubview(hostingView)
        NSLayoutConstraint.activate([
            hostingView.leadingAnchor.constraint(equalTo: leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: trailingAnchor),
            hostingView.topAnchor.constraint(equalTo: topAnchor),
            hostingView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        self.hostingView = hostingView
    }

    func showDragTranslation(_ translation: CGSize) {
        hostingView?.layer?.transform = CATransform3DMakeTranslation(
            translation.width, -translation.height, 0
        )
    }

    func clearDragTranslation() {
        hostingView?.layer?.transform = CATransform3DIdentity
    }
}

private struct SettingsPanelHost: NSViewRepresentable {
    let close: () -> Void
    let dragEnded: (CGSize) -> Void

    final class Coordinator {
        var close: () -> Void
        var dragEnded: (CGSize) -> Void

        init(close: @escaping () -> Void, dragEnded: @escaping (CGSize) -> Void) {
            self.close = close
            self.dragEnded = dragEnded
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(close: close, dragEnded: dragEnded)
    }

    func makeNSView(context: Context) -> SettingsPanelContainerView {
        let container = SettingsPanelContainerView()
        let coordinator = context.coordinator
        container.install(SettingsPanel(
            close: { coordinator.close() },
            dragChanged: { [weak container] in container?.showDragTranslation($0) },
            dragEnded: { [weak container] translation in
                coordinator.dragEnded(translation)
                DispatchQueue.main.async {
                    container?.clearDragTranslation()
                }
            }
        ))
        return container
    }

    func updateNSView(_ nsView: SettingsPanelContainerView, context: Context) {
        context.coordinator.close = close
        context.coordinator.dragEnded = dragEnded
    }
}

private struct MovableSettingsOverlay: View {
    let close: () -> Void
    @State private var offset: CGSize = .zero

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color.black.opacity(0.12)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: close)

                SettingsPanelHost(
                    close: close,
                    dragEnded: { translation in
                        offset = bounded(
                            CGSize(width: offset.width + translation.width,
                                   height: offset.height + translation.height),
                            in: geometry.size
                        )
                    }
                )
                .frame(width: min(SettingsPanel.preferredSize.width, max(1, geometry.size.width - 32)),
                       height: min(SettingsPanel.preferredSize.height, max(1, geometry.size.height - 32)))
                .offset(bounded(offset, in: geometry.size))
                .transition(.opacity.combined(with: .scale(scale: 0.985)))
            }
        }
    }

    private func bounded(_ candidate: CGSize, in viewport: CGSize) -> CGSize {
        let maxX = max(0, (viewport.width - SettingsPanel.preferredSize.width) / 2 - 16)
        let maxY = max(0, (viewport.height - SettingsPanel.preferredSize.height) / 2 - 16)
        return CGSize(width: min(max(candidate.width, -maxX), maxX),
                      height: min(max(candidate.height, -maxY), maxY))
    }
}

/// 收集单元格尺寸(只取高度用于行距推算;水平几何用纯数学,不依赖测量)。
struct CellSizeKey: PreferenceKey {
    static var defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next != .zero { value = next }
    }
}

/// 文件夹面板在窗口坐标系中的 frame(拖出判定用)。
struct PanelFrameKey: PreferenceKey {
    static var defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next != .zero { value = next }
    }
}

private struct ScrollingEntryFrameKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]

    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private enum ScrollingDropZone: Equatable {
    case before
    case after
    case group
}

private struct ScrollingDropTarget: Equatable {
    let entryID: String
    let zone: ScrollingDropZone
}

struct ContentView: View {
    let dismiss: () -> Void
    @ObservedObject private var state = AppState.shared
    @ObservedObject private var store = LayoutStore.shared
    @FocusState private var searchFocused: Bool
    @GestureState private var pageSwipeOffset: CGFloat = 0
    @State private var wallpaperImage: NSImage?
    @State private var wallpaperPath = ""
    @State private var wallpaperGeneration = 0
    @State private var wallpaperCacheKey = ""
    @State private var wallpaperPendingKey = ""
    @State private var showProgramImporter = false
    @State private var programImportError: String?
    @State private var launchingAppName: String?

    // MARK: 网格几何常量(与 pageView 布局参数保持一致)
    private static let hPadding: CGFloat = 70
    private static let gridTop: CGFloat = 20
    private static let edgeMargin: CGFloat = 84

    /// 拖拽落点:插到槽位之间,或落到某条目上(建夹/入夹)。
    enum DropTarget: Equatable {
        case insert(page: Int, slot: Int)
        case onto(page: Int, entryID: String)
    }

    /// 起拖时指针所在的格子(页 + 格序),用于"拿起放回"保护。
    private struct OriginCell: Equatable {
        let page: Int
        let cell: Int
    }

    /// 预览布局里某个条目所在的页与页内槽位。预先建表后，拖动时每格只需 O(1) 查表，
    /// 不必在每帧、每个格子上重复扫描整个预览数组。
    private struct PreviewSlot: Equatable {
        let page: Int
        let slot: Int
    }

    // MARK: 拖拽排序状态(网格内:应用或文件夹图块)
    @State private var draggingEntry: PageEntry?
    @State private var dragGrabOffset: CGSize = .zero
    @State private var dropTarget: DropTarget?
    @State private var dragOrigin: OriginCell?             // 起拖格
    @State private var hasLeftOrigin = false               // 指针是否已离开起拖格
    @State private var containerWidth: CGFloat = 0         // 分页容器宽度(即页宽)
    @State private var containerHeight: CGFloat = 0        // 分页容器高度(用于动态图标尺寸)
    @State private var edgeFlipWork: DispatchWorkItem?
    @State private var edgeFlipDirection = 0
    @State private var pagingAreaFrame: CGRect = .zero     // 分页容器的窗口坐标 frame
    @State private var previewPages: [[PageEntry]]?
    @State private var dragBasePages: [[PageEntry]]?
    @State private var pagedPreviewSlots: [String: PreviewSlot] = [:]   // 预览落点索引表

    // MARK: 从文件夹面板拖出
    @State private var panelDragApp: AppItem?              // 面板内起拖的应用
    @State private var pagingDragPoint = DragPoint()
    @State private var scrollingDragPoint = DragPoint()
    @State private var panelDragPoint = DragPoint()
    @State private var dragCoordinates = DragCoordinates()
    @State private var folderPanelHidden = false           // 拖出边界后面板隐去(视图保留,手势不断)
    @State private var panelFrame: CGRect = .zero          // 面板窗口坐标 frame
    @State private var hoveredEntryID: String?             // 鼠标悬停的图标,提供轻量的反馈
    @State private var scrollingDropTargetID: String?
    @State private var dragGrid = DragGridIndex()
    @State private var dragEntries: [String: PageEntry] = [:]
    @State private var scrollingEntryFrames: [String: CGRect] = [:]
    @State private var panelScrollingTarget: ScrollingDropTarget?
    @State private var verticalDraggingEntry: PageEntry?
    @State private var verticalDropTarget: ScrollingDropTarget?
    @State private var scrollingPreviewEntries: [PageEntry]?
    @State private var scrollingDragBaseEntries: [PageEntry]?
    @State private var scrollingViewportFrame: CGRect = .zero
    @State private var lastVerticalAutoScroll = Date.distantPast

    // The coordinate store is intentionally non-observable. The floating icon
    // observes the matching DragPoint, while the grid reads these values only
    // when resolving a drop target. Updating the pointer must not invalidate
    // ContentView and rebuild the whole grid.
    private var dragLocation: CGPoint { dragCoordinates.paging }
    private var verticalDragLocation: CGPoint { dragCoordinates.scrolling }
    private var panelDragLocation: CGPoint { dragCoordinates.panel }

    private func updatePagingDragLocation(_ location: CGPoint) {
        dragCoordinates.paging = location
        pagingDragPoint.location = location
    }

    private func updateScrollingDragLocation(_ location: CGPoint) {
        dragCoordinates.scrolling = location
        scrollingDragPoint.location = location
    }

    private func updatePanelDragLocation(_ location: CGPoint) {
        dragCoordinates.panel = location
        panelDragPoint.location = location
    }

    private var draggingID: String? {
        draggingEntry?.id ?? verticalDraggingEntry?.id ?? panelDragApp?.id
    }

    // MARK: 重命名对话框状态
    @State private var renameTarget: AppItem?
    @State private var renameText = ""
    @State private var folderRenameID: String?
    @State private var folderRenameText = ""
    // MARK: 简介与卸载状态
    @State private var infoTarget: AppItem?
    @State private var uninstallTarget: AppItem?
    @State private var uninstallRetryTarget: AppItem?
    @State private var uninstallRetryMetadata: AppActions.UninstallMetadata?
    @State private var uninstallResidualCount: Int?
    @State private var uninstallingAppName: String?
    @State private var uninstallError: String?

    private var isFolderRenamePresented: Binding<Bool> {
        Binding(get: { folderRenameID != nil }, set: { presented in
            if !presented { folderRenameID = nil }
        })
    }

    private var isAppRenamePresented: Binding<Bool> {
        Binding(get: { renameTarget != nil }, set: { presented in
            if !presented { renameTarget = nil }
        })
    }

    private var isUninstallPresented: Binding<Bool> {
        Binding(get: { uninstallTarget != nil }, set: { presented in
            if !presented { uninstallTarget = nil }
        })
    }

    private var isUninstallErrorPresented: Binding<Bool> {
        Binding(get: { uninstallError != nil }, set: { presented in
            if !presented { uninstallError = nil }
        })
    }

    /// onto 模式下被悬停的条目(视觉放大提示)。
    private var ontoHighlightID: String? {
        if case .onto(_, let id) = dropTarget { return id }
        return nil
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var mergeCandidate: String?
    @State private var mergeWork: DispatchWorkItem?

    // 同一目标内的鼠标移动不重置计时。离开、翻页或松手时取消。
    private func waitForMerge(_ id: String?, action: @escaping () -> Void = {}) {
        guard mergeCandidate != id else { return }
        mergeWork?.cancel()
        mergeWork = nil
        mergeCandidate = id
        guard let id else { return }
        let work = DispatchWorkItem {
            guard mergeCandidate == id else { return }
            action()
        }
        mergeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.32, execute: work)
    }

    private enum DragMotion {
        static let reflow = Animation.spring(response: 0.30, dampingFraction: 1)
        static let hover = Animation.interactiveSpring(response: 0.18,
                                                       dampingFraction: 0.86,
                                                       blendDuration: 0.06)
    }

    /// 分页与搜索结果共用固定列数:键盘导航需要确定的网格几何。
    private var gridColumns: [GridItem] {
        Array(repeating: GridItem(.fixed(gridCellWidth), spacing: gridColumnSpacing),
              count: gridColumnCount)
    }

    private var gridColumnCount: Int {
        max(1, state.gridColumns)
    }

    private var gridRowCount: Int {
        max(1, state.gridRows)
    }

    /// The width available to the grid after its page margins. This remains the
    /// sizing constraint for icons, but cells no longer expand to consume all of it.
    private var gridAvailableWidth: CGFloat {
        guard containerWidth > 0 else { return 0 }
        return max(0, containerWidth - 2 * Self.hPadding)
    }

    /// Keep the requested spacing when it fits, and compact it on narrow screens.
    private var gridColumnSpacing: CGFloat {
        let requested = CGFloat(state.horizontalSpacing)
        guard containerWidth > 0, gridColumnCount > 1 else { return requested }
        let minimumCellWidth: CGFloat = 48
        let maximum = (gridAvailableWidth - CGFloat(gridColumnCount) * minimumCellWidth)
            / CGFloat(gridColumnCount - 1)
        return min(requested, max(4, maximum))
    }

    /// Width each column could occupy if the grid filled the page. Icon scaling
    /// continues to use this value, preserving the row/column sizing behaviour.
    private var gridAvailableCellWidth: CGFloat {
        guard containerWidth > 0 else { return 112 }
        let usableWidth = max(0, gridAvailableWidth
                              - CGFloat(gridColumnCount - 1) * gridColumnSpacing)
        return max(36, usableWidth / CGFloat(gridColumnCount))
    }

    /// A cell wraps its icon and horizontal padding instead of expanding across
    /// the page. Consequently `horizontalSpacing` is the visible gap between
    /// neighbouring cells rather than a small addition to a large implicit gap.
    private var gridCellWidth: CGFloat {
        min(gridAvailableCellWidth, max(36, gridIconSize + 12))
    }

    private var gridContentWidth: CGFloat {
        CGFloat(gridColumnCount) * gridCellWidth
            + CGFloat(max(0, gridColumnCount - 1)) * gridColumnSpacing
    }

    private func gridLeadingX(pageWidth: CGFloat) -> CGFloat {
        max(0, (pageWidth - gridContentWidth) / 2)
    }

    /// 图标随网格列数/行数缩放，避免设置网格后只有槽位变化而图标大小不变。
    private var gridIconSize: CGFloat {
        guard containerWidth > 0 else { return 72 }
        let cellWidth = gridAvailableCellWidth
        // 连续滚动时行数不是可见区域的约束；按列宽确定稳定图标尺寸，
        // 避免窗口高度或内容高度变化造成图标来回缩放。
        if state.viewMode == .scrolling {
            let base = min(96, max(40, cellWidth * 0.64))
            return min(max(24, cellWidth - 12), max(24, base * state.iconScale))
        }
        guard containerHeight > 0 else { return 72 }
        let rowPitch = (containerHeight - Self.gridTop - 10
                        - CGFloat(max(0, gridRowCount - 1)) * gridRowSpacing)
            / CGFloat(gridRowCount)
        let widthBound = min(160, max(24, cellWidth - 12))
        let heightBound = min(160, max(20, rowPitch - 36))
        let preferred = min(104, max(36, cellWidth * 0.64)) * state.iconScale
        return max(20, min(widthBound, heightBound, preferred))
    }

    /// 行数越多，行间距越紧，保证网格仍然能在当前页面内完整显示。
    private var gridRowSpacing: CGFloat {
        if state.viewMode == .scrolling {
            return CGFloat(state.verticalSpacing)
        }
        guard containerHeight > 0 else { return CGFloat(state.verticalSpacing) }
        let rows = gridRowCount
        guard rows > 1 else { return 0 }
        let usableHeight = max(0, containerHeight - Self.gridTop - 10)
        let minimumCellHeight: CGFloat = 50
        let maximum = (usableHeight - CGFloat(rows) * minimumCellHeight)
            / CGFloat(rows - 1)
        return min(CGFloat(state.verticalSpacing), max(2, maximum))
    }

    private var gridLabelFontSize: CGFloat {
        min(14, max(9, gridIconSize * 0.17))
    }

    private var gridLabelWidth: CGFloat {
        max(36, min(gridCellWidth - 12, max(44, gridIconSize * 1.45)))
    }

    /// Shared by visual layout and drag hit testing, so row changes cannot leave stale geometry.
    private var gridCellHeight: CGFloat {
        gridIconSize + 8 + gridLabelFontSize * 1.2 + 16
    }

    /// 展示用页面:拖拽时用预览布局,并在末尾提供一个空承接页。
    private var displayPages: [[PageEntry]] {
        // Keep the gesture's source view and hit targets in stable slots until drop.
        if state.showSettings {
            let entries = store.pages.flatMap { $0 }
            let capacity = max(1, state.gridColumns * state.gridRows)
            if entries.isEmpty { return [[]] }
            return stride(from: 0, to: entries.count, by: capacity).map {
                Array(entries[$0..<min($0 + capacity, entries.count)])
            }
        }
        var pages = store.pages
        if draggingEntry != nil { pages.append([]) }
        return pages
    }

    /// 连续模式只展示已落盘的条目。它不参与分页拖拽，因此不应因拖拽预览
    /// 多出一个空白承接页，也不应让临时重排状态影响滚动内容。
    private var scrollingEntries: [PageEntry] {
        scrollingDragBaseEntries ?? store.pages.flatMap { $0 }
    }

    /// 预览顺序 → 槽位索引。拖动中每个图标只需查一次表，避免每格线性扫描整个列表。
    private var scrollingPreviewIndexMap: [String: Int] {
        guard let preview = scrollingPreviewEntries else { return [:] }
        var map: [String: Int] = [:]
        map.reserveCapacity(preview.count)
        for (index, entry) in preview.enumerated() {
            map[entry.id] = index
        }
        return map
    }

    /// 搜索结果:前缀/词首/首字母/缩写/拼音多路匹配,按匹配度排序。
    private var filtered: [AppItem] {
        SearchEngine.rank(
            state.effectiveQuery,
            in: store.items,
            favoriteRanks: store.favoriteRanks,
            usageScores: AppUsageStore.shared.scores(for: store.items.map(\.id))
        )
    }

    var body: some View {
        ZStack {
            overlayBackground
                .ignoresSafeArea()
                .allowsHitTesting(false)

            mainContent
                .allowsHitTesting(!state.showSettings && !state.showOnboarding)

            if store.isRefreshing || launchingAppName != nil || uninstallingAppName != nil {
                activityPill
                    .allowsHitTesting(false)
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                    .zIndex(40)
            }

            // 文件夹展开面板(盖在网格之上;拖出时隐去但视图保留,手势不断)
            if let folderID = state.openFolderID {
                folderOverlay(folderID)
                    .opacity(folderPanelHidden ? 0 : 1)
                    .allowsHitTesting(!folderPanelHidden)
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
            }

            // 面板内拖动阶段的浮动图标(根层坐标 = 窗口坐标)
            if let app = panelDragApp, !folderPanelHidden {
                DragFloat(point: panelDragPoint, grab: .zero) {
                    floatingIcon(.app(app))
                }
                    .zIndex(30)
            }

            if state.showSettings {
                MovableSettingsOverlay(close: { state.leaveSettings() })
                    .ignoresSafeArea()
                .zIndex(50)
            }

            if state.showOnboarding {
                PermissionOnboardingOverlay(finish: { state.finishPermissionOnboarding() })
                    .ignoresSafeArea()
                    .zIndex(60)
            }
        }
        .preferredColorScheme(.dark)
        .onAppear { loadWallpaperIfNeeded() }
        .onChange(of: state.backgroundStyle) { _, _ in loadWallpaperIfNeeded() }
        .onReceive(NotificationCenter.default.publisher(for: .launchPointScreenChanged)) { _ in
            loadWallpaperIfNeeded()
        }
        .onChange(of: state.gridColumns) { _, _ in clampPreviewPage() }
        .onChange(of: state.gridRows) { _, _ in clampPreviewPage() }
        .onChange(of: state.showOnboarding) { _, showing in
            if showing { searchFocused = false } else { focusSearch() }
        }
        .fileImporter(isPresented: $showProgramImporter,
                      allowedContentTypes: [.application, .unixExecutable],
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                var added = 0
                for url in urls {
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    if store.addCustomApp(path: url.path) { added += 1 }
                }
                if added == 0 {
                    programImportError = "请选择尚未添加的应用包或可执行文件。"
                }
            case .failure(let error):
                programImportError = "添加程序失败：\(error.localizedDescription)"
            }
        }
        .alert("添加程序", isPresented: Binding(
            get: { programImportError != nil },
            set: { if !$0 { programImportError = nil } }
        )) {
            Button("好", role: .cancel) { programImportError = nil }
        } message: {
            Text(programImportError ?? "")
        }
    }

    private func clampPreviewPage() {
        state.currentPage = min(state.currentPage, max(0, displayPages.count - 1))
    }

    private var mainContent: some View {
        GeometryReader { viewport in
            ZStack {
            // Keep the blank interaction surface behind the controls.  Attaching the
            // menu to the outer VStack makes the grid's transparent layout area win
            // hit testing, which in turn lets right clicks fall through to Desktop.
            // 在透明无边框窗口中用极低透明度而非 Color.clear 保留原生命中像素；
            // 视觉上无差异，但空白区的左键、右键与拖动不会穿透到桌面。
            Color.black.opacity(0.001)
                .contentShape(Rectangle())
                .onTapGesture { dismissBlankArea() }
                .contextMenu { blankAreaMenu }

                VStack(spacing: 16) {
                    searchField

                    if state.effectiveQuery.isEmpty {
                        if state.showFavoritesOnly {
                            favoritesGrid
                        } else if state.viewMode == .scrolling {
                            scrollingGrid
                        } else {
                            pagedGrid
                            pageDots
                        }
                    } else {
                        searchResults
                    }
                }
                .frame(width: viewport.size.width, height: viewport.size.height)
            }
            .frame(width: viewport.size.width, height: viewport.size.height)
            .onAppear { updateContainerWidth(viewport.size.width) }
            .onChange(of: viewport.size.width) { _, width in
                updateContainerWidth(width)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            store.refreshOnWake()
            focusSearch()
        }
        .onReceive(store.$items) { items in
            // 首次扫描只预热屏幕内最常用的一小批，避免应用多时打开启动台就为全部拼音做计算。
            SearchEngine.prewarm(Array(items.prefix(24)))
        }
        // 每次从菜单栏/快捷键重新唤起时:重新对账(捕捉新装/卸载)并聚焦搜索框
        .onReceive(NotificationCenter.default.publisher(for: .refocusSearch)) { _ in
            store.refreshOnWake()
            focusSearch()
        }
        // Esc/隐藏 终止拖拽:不落盘,布局弹回原状;同一次按住期间不得重新开始
        .onReceive(NotificationCenter.default.publisher(for: .cancelDrag)) { _ in
            AppState.shared.dragInhibited = true
            finishDrag()
        }
        // 页数变化时防止停留在已不存在的页
        .onChange(of: store.pages.count) { _, count in
            state.currentPage = min(state.currentPage, max(0, count - 1))
        }
        // 关闭文件夹后把焦点还给搜索框(改名可能夺走过焦点)
        .onChange(of: state.openFolderID) { _, id in
            if id == nil { focusSearch() }
        }
        .onChange(of: state.effectiveQuery) { old, new in
            // 拖拽中打字会切走分页视图、销毁手势:先取消拖拽防状态泄漏
            if AppState.shared.isDragging {
                AppState.shared.dragInhibited = true
                finishDrag()
            }
            // 有效查询变化时重置键盘高亮(结果集变了,旧高亮无意义);
            // 只比较去空白后的值:分页模式误触空格不应清掉高亮
            if old.trimmingCharacters(in: .whitespaces) != new.trimmingCharacters(in: .whitespaces) {
                state.highlightedAppID = nil
            }
        }
        .onChange(of: state.viewMode) { _, mode in
            // 切换到连续滚动时终止分页拖拽，避免旧的命名坐标系和预览页残留。
            if mode == .scrolling, draggingEntry != nil {
                finishDrag()
            }
            if mode != .scrolling {
                finishVerticalDrag()
            }
        }
        // 布局变更后若展开的文件夹已不存在(被解散),自动收起
        .onReceive(store.objectWillChange) { _ in
            DispatchQueue.main.async {
                if let id = state.openFolderID, !store.isFolderID(id) {
                    state.openFolderID = nil
                }
            }
        }
        // 重命名应用对话框
        .alert("重命名应用", isPresented: isAppRenamePresented) {
            TextField("名称", text: $renameText)
            Button("确定") {
                if let app = renameTarget {
                    store.setAlias(app.id, alias: renameText)
                }
                renameTarget = nil
            }
            Button("取消", role: .cancel) { renameTarget = nil }
        } message: {
            Text("留空则恢复默认名称")
        }
        // 重命名文件夹对话框
        .alert("重命名文件夹", isPresented: isFolderRenamePresented) {
            TextField("名称", text: $folderRenameText)
            Button("确定") {
                if let id = folderRenameID {
                    store.renameFolder(id, to: folderRenameText)
                }
                folderRenameID = nil
            }
            Button("取消", role: .cancel) { folderRenameID = nil }
        }
        // 应用简介面板
        .sheet(item: $infoTarget) { app in
            AppInfoPanel(app: app)
        }
        // 卸载确认
        .alert("卸载“\(uninstallTarget?.displayName ?? "")”?", isPresented: isUninstallPresented) {
            Button("移到废纸篓", role: .destructive) {
                if let app = uninstallTarget {
                    performUninstall(app)
                }
                uninstallTarget = nil
            }
            Button("取消", role: .cancel) { uninstallTarget = nil }
        } message: {
            if let residuals = uninstallResidualCount {
                Text(residuals > 0
                     ? "应用本体与 \(residuals) 项残留数据(缓存、偏好设置等)将一并移到废纸篓,可随时恢复。"
                     : "应用将被移到废纸篓,可随时恢复。")
            } else {
                Text("正在检查可清理的关联数据…应用本体与可识别的残留会移到废纸篓,可随时恢复。")
            }
        }
        // 卸载失败提示
        .alert("卸载未完全完成", isPresented: isUninstallErrorPresented) {
            if uninstallRetryTarget != nil {
                Button("重试清理残留") {
                    if let app = uninstallRetryTarget {
                        performUninstall(app)
                    }
                }
            }
            Button("好", role: .cancel) { uninstallError = nil }
        } message: {
            Text(uninstallError ?? "")
        }
    }

    private func dismissBlankArea() {
        dismiss()
    }

    private var activityPill: some View {
        VStack {
            Spacer()
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                    .tint(AppTheme.blue)
                Text(launchingAppName.map { "正在打开 \($0)" }
                    ?? uninstallingAppName.map { "正在卸载 \($0)" }
                    ?? "正在更新应用")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(AppTheme.charcoal)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(AppTheme.paper.opacity(0.92), in: Capsule())
            .overlay(Capsule().stroke(AppTheme.separator, lineWidth: 1))
            .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
            .padding(.bottom, 54)
        }
        .animation(.easeOut(duration: 0.16), value: store.isRefreshing)
        .animation(.easeOut(duration: 0.16), value: launchingAppName)
        .animation(.easeOut(duration: 0.16), value: uninstallingAppName)
    }

    /// Start one uninstall operation and keep the retry target if only part of
    /// the cleanup succeeds. The actual worker never runs on the main thread.
    private func performUninstall(_ app: AppItem) {
        guard uninstallingAppName == nil else { return }
        uninstallingAppName = app.displayName
        uninstallError = nil
        AppActions.uninstall(
            appURL: app.url,
            bundleID: app.bundleID,
            snapshot: uninstallRetryMetadata,
            onMetadata: { uninstallRetryMetadata = $0 },
            beforeFinderFallback: {
                dismiss()   // Finder 的管理员认证弹窗不能被全屏层挡住
            },
            completion: { error in
                uninstallingAppName = nil
                if error == nil, store.customAppPaths().contains(app.id) {
                    // A manually imported app is protected from automatic
                    // layout pruning while its path is configured as custom.
                    // Remove that source after a successful uninstall so the
                    // next refresh cannot preserve a ghost record.
                    store.removeCustomApp(path: app.id)
                }
                store.refreshAsync()
                if let error {
                    uninstallRetryTarget = app
                    uninstallError = error
                    // 覆盖层可能已收起,重新唤起以展示错误
                    (NSApp.delegate as? AppDelegate)?.showOverlay()
                } else {
                    uninstallRetryTarget = nil
                    uninstallRetryMetadata = nil
                }
            }
        )
    }

    private func prepareUninstall(_ app: AppItem) {
        guard uninstallingAppName == nil else { return }
        uninstallRetryMetadata = nil
        uninstallTarget = app
        uninstallResidualCount = nil
        let appID = app.id
        let appURL = app.url
        let bundleID = app.bundleID
        DispatchQueue.global(qos: .utility).async {
            let count = AppActions.residualPaths(appURL: appURL, bundleID: bundleID).count
            DispatchQueue.main.async {
                guard uninstallTarget?.id == appID else { return }
                uninstallResidualCount = count
            }
        }
    }

    @ViewBuilder
    private var overlayBackground: some View {
        if state.backgroundStyle == .wallpaper, let image = wallpaperImage {
            ZStack {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                    .clipped()
                if state.blurWallpaper {
                    Rectangle()
                        .fill(.ultraThinMaterial)
                        .opacity(0.82)
                } else {
                    Color.black.opacity(0.22)
                }
            }
        } else {
            ZStack {
                Color.black.opacity(0.62)
                Rectangle().fill(.ultraThinMaterial).opacity(0.88)
            }
        }
    }

    /// 壁纸按覆盖窗口所在显示器异步缩略加载。每次请求都带 generation，
    /// 切屏或快速换壁纸后，旧任务即使晚完成也不会覆盖新结果。
    private func loadWallpaperIfNeeded() {
        guard state.backgroundStyle == .wallpaper,
              let request = (NSApp.delegate as? AppDelegate)?.wallpaperLoadRequest() else {
            wallpaperGeneration += 1
            wallpaperPendingKey = ""
            wallpaperImage = nil
            wallpaperPath = ""
            wallpaperCacheKey = ""
            return
        }
        guard wallpaperCacheKey != request.cacheKey || wallpaperImage == nil else { return }
        guard wallpaperPendingKey != request.cacheKey else { return }

        wallpaperGeneration += 1
        let generation = wallpaperGeneration
        wallpaperPendingKey = request.cacheKey
        DispatchQueue.global(qos: .utility).async {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: request.maxPixelSize
            ]
            var decoded: (url: URL, image: CGImage)?
            for url in request.urls {
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let image = CGImageSourceCreateThumbnailAtIndex(
                        source, 0, options as CFDictionary
                      ) else { continue }
                decoded = (url, image)
                break
            }
            guard let decoded else {
                // 保留上一张已成功壁纸；下次唤起或切屏会再次请求。
                DispatchQueue.main.async {
                    guard wallpaperGeneration == generation else { return }
                    wallpaperPendingKey = ""
                }
                return
            }
            DispatchQueue.main.async {
                guard wallpaperGeneration == generation,
                      state.backgroundStyle == .wallpaper else { return }
                wallpaperPendingKey = ""
                wallpaperCacheKey = request.cacheKey
                wallpaperPath = decoded.url.path
                wallpaperImage = NSImage(cgImage: decoded.image, size: .zero)
            }
        }
    }

    // MARK: - 右键菜单

    /// 应用右键菜单(网格/搜索结果/文件夹面板通用)。
    @ViewBuilder
    private func appContextMenu(_ app: AppItem) -> some View {
        Button {
            store.toggleFavorite(app.id)
        } label: {
            Label(store.isFavorite(app.id) ? "取消收藏" : "收藏置顶",
                  systemImage: store.isFavorite(app.id) ? "star.slash" : "star")
        }
        Divider()
        Button("在 Finder 中显示") {
            NSWorkspace.shared.activateFileViewerSelecting([app.url])
            dismiss()   // 覆盖层在最顶层,不关掉会把 Finder 窗口完全挡住
        }
        Button("显示简介") {
            infoTarget = app
        }
        Button("添加到程序坞") {
            AppActions.addToDock(app.url)
        }
        Divider()
        // 排除:应用当前所在的文件夹(移入自己所在夹是无效操作)与正展开的文件夹
        let currentFolder = store.containingFolderID(of: app.id)
        let folders = store.allFolders().filter {
            $0.id != state.openFolderID && $0.id != currentFolder
        }
        if !folders.isEmpty {
            Menu("移动到文件夹") {
                ForEach(folders, id: \.id) { folder in
                    Button(folder.name) {
                        store.addToFolder(app.id, folderID: folder.id)
                    }
                }
            }
        }
        Button("重命名…") {
            renameText = app.displayName
            renameTarget = app
        }
        Divider()
        Button("隐藏") {
            store.setHidden(app.id, hidden: true)
        }
        let isCustomStandaloneProgram = app.url.pathExtension.caseInsensitiveCompare("app") != .orderedSame
            && store.customAppPaths().contains(app.id)
        if isCustomStandaloneProgram {
            Divider()
            Button("从启动台移除") {
                store.removeCustomApp(path: app.id)
            }
        }
        // 系统应用受 SIP 保护不可卸载;独立可执行文件也不显示卸载入口
        if AppActions.isUninstallableApp(at: app.url) {
            Divider()
            Button("卸载…") {
                prepareUninstall(app)
            }
        }
    }

    /// 文件夹图块右键菜单。
    @ViewBuilder
    private func folderContextMenu(_ info: FolderInfo) -> some View {
        Button("重命名…") {
            folderRenameText = info.name
            folderRenameID = info.id
        }
        Divider()
        Button("解散文件夹") {
            store.dissolveFolder(info.id)
        }
    }

    /// 空白区域右键菜单。
    @ViewBuilder
    private var blankAreaMenu: some View {
        let hidden = store.hiddenApps()
        if !hidden.isEmpty {
            Menu("已隐藏的应用") {
                ForEach(hidden) { app in
                    Button(app.displayName) {
                        store.setHidden(app.id, hidden: false)
                        // 跳到应用回归的页面,给出可见反馈
                        if let page = store.displayPageIndex(ofApp: app.id) {
                            state.currentPage = min(page, max(0, store.pages.count - 1))
                        }
                    }
                }
            }
            Divider()
        }
        Button("返回桌面") {
            dismiss()
        }
        Button("重新扫描应用") {
            store.refreshAsync()
        }
        Button("添加程序…") {
            showProgramImporter = true
        }
        Divider()
        Button("设置…") {
            (NSApp.delegate as? AppDelegate)?.showSettingsWindow()
        }
        Divider()
        Button("完全退出") {
            NSApp.terminate(nil)
        }
        Button("退出并关闭开机启动") {
            (NSApp.delegate as? AppDelegate)?.performStopBackgroundAndQuit()
        }
    }

    // MARK: - 搜索框

    private func refreshComposition(_ editor: NSTextView) {
        // AppKit 完成这一轮编辑后 markedRange 才稳定，提交和取消都回到绑定值。
        DispatchQueue.main.async { [weak editor] in
            guard searchFocused, let editor, editor === NSApp.keyWindow?.firstResponder,
                  !state.showSettings, !state.folderTitleEditing,
                  editor.window?.attachedSheet == nil else { return }
            let preview = SearchEngine.compositionPreview(editor.string, markedRange: editor.markedRange())
            if state.composingQuery != preview { state.composingQuery = preview }
        }
    }

    private var searchField: some View {
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(AppTheme.secondaryText)
            TextField("搜索应用…", text: $state.query)
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .font(.system(size: 15))
                .foregroundStyle(AppTheme.charcoal)
                .tint(AppTheme.blue)
                .onReceive(NotificationCenter.default.publisher(for: NSTextStorage.didProcessEditingNotification)) { note in
                    guard Thread.isMainThread, searchFocused,
                          let editor = NSApp.keyWindow?.firstResponder as? NSTextView,
                          let storage = note.object as? NSTextStorage,
                          storage === editor.textStorage else { return }
                    refreshComposition(editor)
                }
                .onReceive(NotificationCenter.default.publisher(for: NSText.didChangeNotification)) { note in
                    guard Thread.isMainThread, searchFocused, let editor = note.object as? NSTextView,
                          editor === NSApp.keyWindow?.firstResponder else { return }
                    refreshComposition(editor)
                }
                .onChange(of: searchFocused) { _, focused in
                    if !focused { state.composingQuery = nil }
                }
            Button {
                state.showFavoritesOnly.toggle()
                state.highlightedAppID = nil
            } label: {
                Image(systemName: state.showFavoritesOnly ? "star.fill" : "star")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(state.showFavoritesOnly ? .yellow : AppTheme.secondaryText)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(state.showFavoritesOnly ? "显示全部应用" : "只显示收藏")
            .accessibilityLabel(state.showFavoritesOnly ? "显示全部应用" : "只显示收藏")
        }
        .font(.system(size: 15))
        .foregroundStyle(AppTheme.charcoal)
        .environment(\.colorScheme, .light)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: 460)
            .background(AppTheme.paper.opacity(0.9), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12)
                .stroke(searchFocused ? AppTheme.blue.opacity(0.82) : AppTheme.separator,
                        lineWidth: searchFocused ? 1.5 : 1))
            .padding(.top, 52)
            .onSubmit {
                // 搜索后按回车直接打开第一个结果(纯空白查询不触发)
                if !state.effectiveQuery.isEmpty, let first = filtered.first {
                    launch(first)
                }
            }
    }

    private func focusSearch() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            if !state.showOnboarding { searchFocused = true }
        }
    }

    // MARK: - 分页网格(横向翻页 + 跟手拖拽 + 图标拖拽排序)

    private var pagedGrid: some View {
        GeometryReader { geo in
            let width = geo.size.width
            ZStack(alignment: .topLeading) {
                // 只让图标间隙与网格外空白触发翻页。图标本身仍由它自己的
                // 拖拽手势处理，避免父级分页与排序手势竞争。
                Color.black.opacity(0.001)
                    .contentShape(Rectangle())
                    .highPriorityGesture(TapGesture().onEnded { dismissBlankArea() })
                    .simultaneousGesture(pageSwipeGesture(width: width))
                    .contextMenu { blankAreaMenu }

                HStack(spacing: 0) {
                    ForEach(displayPages.indices, id: \.self) { pageIndex in
                        Group {
                            // 只构建当前页及相邻页。大量应用时不再因图标缩放或
                            // hover 让十几页离屏 NSImage 一起参与布局。
                            if abs(pageIndex - state.currentPage) <= 1
                                || displayPages[pageIndex].contains(where: { $0.id == draggingEntry?.id }) {
                                pageView(pageIndex: pageIndex, width: width)
                            } else {
                                Color.clear
                            }
                        }
                            .frame(width: width, height: geo.size.height, alignment: .top)
                    }
                }
                // 拖拽位移实时叠加到页面偏移上,还原跟手感
                .offset(x: -CGFloat(state.currentPage) * width + pageSwipeOffset)

                // 跟随指针的浮动图标(拖拽中)
                if let entry = draggingEntry {
                    DragFloat(point: pagingDragPoint, grab: dragGrabOffset) {
                        floatingIcon(entry)
                    }
                        .zIndex(10)
                }
            }
            .coordinateSpace(name: "pagingArea")         // 指针/浮动图标用:静止坐标系
            .onAppear {
                containerHeight = geo.size.height
                pagingAreaFrame = geo.frame(in: .global)
            }
            .onChange(of: geo.size) { _, size in
                containerHeight = size.height
                pagingAreaFrame = geo.frame(in: .global)
            }
        }
        .clipped()
    }

    private var scrollingGrid: some View {
        // GeometryReader 位于剩余的主内容区域，而不是 ScrollView 内容内部。
        // 这样它拿到的是稳定的视口高度，不会被连续网格的内容高度反向撑大。
        GeometryReader { geo in
            let previewIndex = scrollingPreviewIndexMap
            ScrollViewReader { scrollProxy in
                ZStack(alignment: .topLeading) {
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVGrid(columns: gridColumns, spacing: gridRowSpacing) {
                            // 拖动中 ForEach 顺序固定为起拖时的基准，只让每个图标用 offset
                            // 挪到预览槽位：既不重建正在拖的视图，也不依赖 LazyVGrid 的重排动画。
                            ForEach(Array(scrollingEntries.enumerated()), id: \.element.id) { index, entry in
                                scrollingEntryCell(entry,
                                                   layoutIndex: index,
                                                   targetIndex: previewIndex[entry.id] ?? index,
                                                   scrollProxy: scrollProxy)
                                    .id(entry.id)
                            }
                        }
                        .frame(width: gridContentWidth)
                        .frame(maxWidth: .infinity, alignment: .top)
                        .padding(.top, Self.gridTop)
                        .padding(.bottom, 44)
                    }
                    .background(Color.black.opacity(0.001))
                    .contentShape(Rectangle())
                    .scrollDisabled(verticalDraggingEntry != nil || panelDragApp != nil)
                    .onTapGesture { dismissBlankArea() }
                    .contextMenu { blankAreaMenu }

                    if let entry = verticalDraggingEntry {
                        DragFloat(point: scrollingDragPoint, grab: .zero,
                                  origin: geo.frame(in: .global).origin) {
                            floatingIcon(entry)
                        }
                            .zIndex(20)
                    } else if let app = panelDragApp, folderPanelHidden {
                        DragFloat(point: panelDragPoint, grab: .zero,
                                  origin: geo.frame(in: .global).origin) {
                            floatingIcon(.app(app))
                        }
                            .zIndex(20)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .clipped()
                .onAppear { updateScrollingViewport(geo) }
                .onChange(of: geo.size) { _, _ in updateScrollingViewport(geo) }
                .onPreferenceChange(ScrollingEntryFrameKey.self) { frames in
                    guard frames != scrollingEntryFrames else { return }
                    scrollingEntryFrames = frames
                    if verticalDraggingEntry != nil || folderPanelHidden { dragGrid = DragGridIndex(frames) }
                    if let source = verticalDraggingEntry {
                        updateVerticalTarget(at: verticalDragLocation, source: source)
                        autoScrollVertically(at: verticalDragLocation, proxy: scrollProxy)
                    } else if let source = panelDragApp, folderPanelHidden {
                        updatePanelScrollingTarget(at: panelDragLocation, source: source)
                        autoScrollVertically(at: panelDragLocation, proxy: scrollProxy)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func scrollingEntryCell(_ entry: PageEntry,
                                    layoutIndex: Int,
                                    targetIndex: Int,
                                    scrollProxy: ScrollViewProxy) -> some View {
        // 让位：ForEach 顺序固定为起拖时的基准，图标只是用 offset 从基准槽滑到预览槽。
        // offset 是 animatable 的属性，弹簧位移一定生效，不会出现 LazyVGrid 重排时的瞬移。
        let columns = max(1, gridColumnCount)
        let columnShift = targetIndex % columns - layoutIndex % columns
        let rowShift = targetIndex / columns - layoutIndex / columns
        let offsetX = CGFloat(columnShift) * (gridCellWidth + gridColumnSpacing)
        let offsetY = CGFloat(rowShift) * (gridCellHeight + gridRowSpacing)

        return entryCell(entry, allowsReordering: false, handlesTap: true)
            .frame(width: gridCellWidth, height: gridCellHeight)
            // 原位留一个淡出的空槽，浮动图标才有“被拿起来”的层次感。
            .opacity(draggingID == entry.id ? 0.12 : 1)
            .overlay {
                if draggingID == entry.id {
                    RoundedRectangle(cornerRadius: 18)
                        .strokeBorder(AppTheme.paper.opacity(0.30),
                                      style: StrokeStyle(lineWidth: 1.5, dash: [5, 5]))
                        .padding(6)
                        .transition(.opacity)
                        .allowsHitTesting(false)
                }
            }
            .scaleEffect(!reduceMotion && scrollingDropTargetID == entry.id ? 1.06 : 1)
            .animation(reduceMotion ? nil : DragMotion.hover, value: scrollingDropTargetID == entry.id)
            .zIndex(scrollingDropTargetID == entry.id ? 1 : 0)
            .overlay(alignment: .topTrailing) {
                if scrollingDropTargetID == entry.id,
                   verticalDropTarget?.zone == .group || panelScrollingTarget?.zone == .group {
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(AppTheme.blue)
                        .padding(6)
                        .background(.regularMaterial, in: Circle())
                        .overlay(Circle().stroke(AppTheme.blue.opacity(0.24), lineWidth: 1))
                        .shadow(color: AppTheme.blue.opacity(0.2), radius: 5, y: 2)
                        .allowsHitTesting(false)
                }
            }
            .highPriorityGesture(verticalDragGesture(entry, scrollProxy: scrollProxy))
            .offset(x: offsetX, y: offsetY)
            .animation(reduceMotion ? nil : DragMotion.reflow, value: targetIndex)
            // 上报的是未位移的基准槽，落点判定才不会被正在让位的图标带偏。
            .background {
                GeometryReader { geometry in
                    Color.clear.preference(
                        key: ScrollingEntryFrameKey.self,
                        value: [entry.id: geometry.frame(in: .global)]
                    )
                }
            }
    }

    private func scrollingDropZone(at location: CGPoint,
                                   size: CGSize,
                                   source: PageEntry) -> ScrollingDropZone {
        let width = max(1, size.width)
        let height = max(1, size.height)
        let inCenter = location.x > width * 0.15 && location.x < width * 0.85
            && location.y > height * 0.25 && location.y < height * 0.75
        if inCenter, case .app = source {
            return .group
        }
        // The list is row-major: left/right, not top/bottom, determines insertion.
        return location.x < width / 2 ? .before : .after
    }

    private func verticalDragGesture(_ entry: PageEntry,
                                     scrollProxy: ScrollViewProxy) -> some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .global)
            .onChanged { drag in
                guard !AppState.shared.dragInhibited else { return }
                if verticalDraggingEntry == nil {
                    verticalDraggingEntry = entry
                    let base = store.pages.flatMap { $0 }
                    prepareDragGrid(base)
                    scrollingPreviewEntries = base
                    hoveredEntryID = nil
                    AppState.shared.isDragging = true
                }
                // 浮层单独观察指针。每次都更新，避免松手前最后一个事件被丢弃。
                updateScrollingDragLocation(drag.location)
                updateVerticalTarget(at: drag.location, source: entry)
                autoScrollVertically(at: drag.location, proxy: scrollProxy)
            }
            .onEnded { drag in
                AppState.shared.dragInhibited = false
                guard verticalDraggingEntry?.id == entry.id else { return }
                if hypot(drag.translation.width, drag.translation.height) < 3 {
                    finishVerticalDrag()
                    activate(entry)
                } else {
                    // Commit the exact anchor represented by the visible blue marker.
                    // onEnded can report a slightly shifted final location; resolving it
                    // again here changed the anchor without giving SwiftUI a frame to draw
                    // the new marker, so the persisted item landed one slot too early.
                    if verticalDropTarget == nil {
                        updateScrollingDragLocation(drag.location)
                        updateVerticalTarget(at: drag.location, source: entry)
                    }
                    commitVerticalDrag()
                }
            }
    }

    private func prepareDragGrid(_ entries: [PageEntry]) {
        scrollingDragBaseEntries = entries
        dragEntries = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        dragGrid = DragGridIndex(scrollingEntryFrames)
    }

    private func updateVerticalTarget(at location: CGPoint, source: PageEntry) {
        if scrollingEntryFrames[source.id]?.contains(location) == true {
            waitForMerge(nil)
            verticalDropTarget = nil
            scrollingDropTargetID = nil
            // 回到原位等同取消让位：图标弹回起拖时的排列。
            if scrollingPreviewEntries != nil {
                scrollingPreviewEntries = scrollingDragBaseEntries
            }
            return
        }
        guard let (id, nearestFrame) = dragGrid.nearest(location, excluding: source.id),
              let target = dragEntries[id] else {
            waitForMerge(nil)
            if scrollingPreviewEntries != nil {
                scrollingPreviewEntries = scrollingDragBaseEntries
            }
            return
        }

        let local = CGPoint(x: location.x - nearestFrame.minX,
                            y: location.y - nearestFrame.minY)
        var zone = scrollingDropZone(at: local, size: nearestFrame.size, source: source)
        if !nearestFrame.insetBy(dx: -8, dy: -8).contains(location), zone == .group {
            zone = location.x < nearestFrame.midX ? .before : .after
        }
        if zone == .group {
            waitForMerge(target.id) {
                guard verticalDraggingEntry?.id == source.id else { return }
                verticalDropTarget = ScrollingDropTarget(entryID: target.id, zone: .group)
                scrollingDropTargetID = target.id
                scrollingPreviewEntries = scrollingPreview(source: source, target: target, zone: .group)
            }
            if scrollingDropTargetID == target.id { return }
            zone = location.x < nearestFrame.midX ? .before : .after
        } else {
            waitForMerge(nil)
        }
        let next = ScrollingDropTarget(entryID: target.id, zone: zone)
        guard next != verticalDropTarget else { return }
        verticalDropTarget = next
        scrollingDropTargetID = zone == .group ? target.id : nil

        // 让位动画由每个格子的 .animation(value:) 驱动。这里不再包事务：
        // 快速来回拖动时每帧新建事务会不断打断正在跑的弹簧，反而更卡。
        scrollingPreviewEntries = scrollingPreview(source: source, target: target, zone: zone)
    }

    private func scrollingPreview(source: PageEntry,
                                  target: PageEntry,
                                  zone: ScrollingDropZone) -> [PageEntry] {
        var entries = scrollingDragBaseEntries ?? store.pages.flatMap { $0 }
        // 建夹/入夹预览不移除源视图。源视图一旦从 ForEach 消失，
        // SwiftUI 可能中断它的 DragGesture，导致松手回调丢失、拖动状态卡住。
        guard zone != .group else { return entries }
        entries.removeAll { $0.id == source.id }
        guard let targetIndex = entries.firstIndex(where: { $0.id == target.id }) else {
            return entries
        }
        entries.insert(source, at: targetIndex + (zone == .after ? 1 : 0))
        return entries
    }

    private func autoScrollVertically(at location: CGPoint, proxy: ScrollViewProxy) {
        guard scrollingViewportFrame != .zero else { return }
        let direction: Int
        if location.y < scrollingViewportFrame.minY + 72 {
            direction = -1
        } else if location.y > scrollingViewportFrame.maxY - 72 {
            direction = 1
        } else {
            return
        }
        let now = Date()
        guard now.timeIntervalSince(lastVerticalAutoScroll) >= 0.085 else { return }
        lastVerticalAutoScroll = now

        let ordered = scrollingEntries
        guard !ordered.isEmpty else { return }
        // 单次遍历取可见区间：原来是 filter + compactMap + 每个 frame 再线性查找索引，
        // 应用多时这一步是 O(n²)，拖动到边缘时会直接拖慢主线程。
        var firstVisible: Int?
        var lastVisible: Int?
        for (index, entry) in ordered.enumerated() {
            guard let frame = scrollingEntryFrames[entry.id],
                  scrollingViewportFrame.intersects(frame) else { continue }
            if firstVisible == nil { firstVisible = index }
            lastVisible = index
        }
        let anchorIndex = direction < 0 ? firstVisible : lastVisible
        guard let anchorIndex else { return }
        let destination = min(max(anchorIndex + direction * max(1, gridColumnCount), 0),
                              ordered.count - 1)
        proxy.scrollTo(ordered[destination].id,
                       anchor: direction < 0 ? .top : .bottom)
    }

    private func commitVerticalDrag() {
        guard let source = verticalDraggingEntry,
              let targetInfo = verticalDropTarget,
              let target = store.pages.flatMap({ $0 }).first(where: { $0.id == targetInfo.entryID }) else {
            finishVerticalDrag()
            return
        }
        // 松手时“基准布局 + offset”已经与落盘后的布局重合，这里关掉动画直接对齐，
        // 否则图标会先滑到预览槽位、再被新布局拉一次，看起来像抖了一下。
        withTransaction(Transaction(animation: nil)) {
            scrollingPreviewEntries = nil
            scrollingDragBaseEntries = nil
            performScrollingDrop(source: source, onto: target, zone: targetInfo.zone)
        }
        finishVerticalDrag()
    }

    private func finishVerticalDrag() {
        waitForMerge(nil)
        dragGrabOffset = .zero
        dragEntries = [:]
        dragGrid = DragGridIndex()
        verticalDraggingEntry = nil
        verticalDropTarget = nil
        scrollingPreviewEntries = nil
        scrollingDragBaseEntries = nil
        scrollingDropTargetID = nil
        AppState.shared.isDragging = false
    }

    private func performScrollingDrop(source: PageEntry,
                                      onto target: PageEntry?,
                                      zone: ScrollingDropZone) {
        scrollingDropTargetID = nil
        guard source.id != target?.id else { return }

        if zone == .group,
           let target,
           case .app(let app) = source {
            if store.isFolderID(target.id) {
                store.addToFolder(app.id, folderID: target.id)
            } else if case .app = target {
                store.createFolder(dragging: app.id,
                                   onto: target.id,
                                   name: "未命名文件夹")
            }
            return
        }

        if let target {
            store.moveEntry(source.id, relativeTo: target.id, after: zone == .after)
        } else {
            let lastPage = max(0, store.pages.count - 1)
            store.moveEntry(source.id, toPage: lastPage, slot: store.pages.last?.count ?? 0)
        }
    }

    private func updateScrollingViewport(_ geometry: GeometryProxy) {
        let size = geometry.size
        scrollingViewportFrame = geometry.frame(in: .global)
        // GeometryReader 会经历若干次极小的布局调整；过滤无意义更新，避免重建网格。
        guard abs(containerWidth - size.width) > 0.5 || abs(containerHeight - size.height) > 0.5 else {
            return
        }
        containerWidth = size.width
        containerHeight = size.height
    }

    private func updateContainerWidth(_ width: CGFloat) {
        guard abs(containerWidth - width) > 0.5 else { return }
        containerWidth = width
    }

    private func pageSwipeGesture(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 8)
            .updating($pageSwipeOffset) { value, offset, _ in
                // 父级翻页只响应横向拖动；图标排序和纵向误触不会再
                // 同时改变页偏移，避免触控板上出现“卡住/死机”感。
                guard !AppState.shared.isDragging,
                      abs(value.translation.width) >= abs(value.translation.height) else {
                    offset = 0
                    return
                }
                offset = value.translation.width
            }
            .onEnded { value in
                guard !AppState.shared.isDragging,
                      abs(value.translation.width) >= abs(value.translation.height) else { return }
                // 按预测终点(含速度)决定翻页,轻甩也能翻
                let predicted = value.predictedEndTranslation.width
                if predicted < -width / 4 {
                    state.flipPage(1)
                } else if predicted > width / 4 {
                    state.flipPage(-1)
                }
            }
    }

    private func pageView(pageIndex: Int, width: CGFloat) -> some View {
        let entries = pageIndex < store.pages.count ? store.pages[pageIndex] : []
        return LazyVGrid(columns: gridColumns, spacing: gridRowSpacing) {
            ForEach(Array(entries.enumerated()), id: \.element.id) { localIndex, entry in
                pagedEntryCell(entry, localIndex: localIndex, pageIndex: pageIndex)
            }
        }
        .frame(width: gridContentWidth)
        .padding(.top, Self.gridTop)
        .frame(width: width, alignment: .top)
    }

    /// 分页网格里的一格：按预览槽位让位。跨页移动不在这里位移（等翻页后页内重算），
    /// 避免图标被页码容器裁切或与相邻页重叠。
    private func pagedEntryCell(_ entry: PageEntry,
                                localIndex: Int,
                                pageIndex: Int) -> some View {
        let columns = max(1, gridColumnCount)
        let target = pagedPreviewSlots[entry.id]
        let targetSlot = target?.page == pageIndex ? (target?.slot ?? localIndex) : localIndex
        let columnShift = targetSlot % columns - localIndex % columns
        let rowShift = targetSlot / columns - localIndex / columns
        let offsetX = CGFloat(columnShift) * (gridCellWidth + gridColumnSpacing)
        let offsetY = CGFloat(rowShift) * (gridCellHeight + gridRowSpacing)

        return entryCell(entry)
            .frame(width: gridCellWidth, height: gridCellHeight)
            .scaleEffect(!reduceMotion && ontoHighlightID == entry.id ? 1.06 : 1)
            .animation(reduceMotion ? nil : DragMotion.hover, value: ontoHighlightID == entry.id)
            .overlay(alignment: .topTrailing) {
                if draggingEntry != nil && ontoHighlightID == entry.id {
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(AppTheme.blue)
                        .padding(6)
                        .background(.regularMaterial, in: Circle())
                        .overlay(Circle().stroke(AppTheme.blue.opacity(0.24), lineWidth: 1))
                        .shadow(color: AppTheme.blue.opacity(0.2), radius: 5, y: 2)
                        .allowsHitTesting(false)
                }
            }
            .offset(x: offsetX, y: offsetY)
            .animation(reduceMotion ? nil : DragMotion.reflow, value: targetSlot)
    }

    @ViewBuilder
    private func entryCell(_ entry: PageEntry,
                           allowsReordering: Bool = true,
                           handlesTap: Bool = true) -> some View {
        Group {
            switch entry {
            case .app(let app):
                if allowsReordering {
                    appCell(app, handlesTap: true)
                        // 拖拽中的条目在预览槽位处半透明显示,作为落点指示
                        .opacity(app.id == draggingID ? 0.18 : 1)
                        .highPriorityGesture(iconDragGesture(entry))
                } else {
                    appCell(app, handlesTap: handlesTap)
                }
            case .folder(let info):
                if allowsReordering {
                    folderCell(info, handlesTap: true)
                        .opacity(info.id == draggingID ? 0.18 : 1)
                        .highPriorityGesture(iconDragGesture(entry))   // 文件夹图块同样可拖动排序
                } else {
                    folderCell(info, handlesTap: handlesTap)
                }
            }
        }
    }

    // MARK: - 文件夹

    /// 文件夹图块:托盘 + 2×2 成员预览 + 名称。
    @ViewBuilder
    private func folderCell(_ info: FolderInfo, handlesTap: Bool = true) -> some View {
        let cell = VStack(spacing: 8) {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 6),
                                GridItem(.flexible(), spacing: 6)], spacing: 6) {
                ForEach(0..<4, id: \.self) { i in
                    if i < info.preview.count {
                        Image(nsImage: info.preview[i].icon)
                            .resizable()
                            .interpolation(.medium)
                            .frame(width: gridIconSize * 0.34, height: gridIconSize * 0.34)
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                    } else {
                        Color.clear.frame(width: gridIconSize * 0.34, height: gridIconSize * 0.34)
                    }
                }
            }
            .padding(8)
            .frame(width: gridIconSize, height: gridIconSize)
            .background(AppTheme.paper.opacity(0.22), in: RoundedRectangle(cornerRadius: 16))
            Text(info.name.isEmpty ? "未命名文件夹" : info.name)
                .font(.system(size: gridLabelFontSize))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: gridLabelWidth)
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 6)
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(info.id == state.highlightedAppID
                      ? AppTheme.blue.opacity(0.34)
                      : AppTheme.paper.opacity(hoveredEntryID == info.id ? 0.16 : 0))
        )
        .scaleEffect(cellScale(for: info.id))
        .shadow(color: .black.opacity(hoveredEntryID == info.id ? 0.24 : 0),
                radius: hoveredEntryID == info.id ? 12 : 0,
                y: hoveredEntryID == info.id ? 5 : 0)
        .zIndex(hoveredEntryID == info.id ? 2 : 0)
        .contentShape(Rectangle())
        .onHover { inside in
            guard !AppState.shared.isDragging else { return }
            hoveredEntryID = inside ? info.id : nil
        }
        .animation(AppState.shared.isDragging
                   ? nil : DragMotion.hover,
                   value: cellScale(for: info.id))
        .contextMenu { folderContextMenu(info) }
        if handlesTap {
            cell.onTapGesture { state.openFolder(info.id) }
        } else {
            cell
        }
    }

    /// 文件夹展开面板:标题可点击改名,成员网格,点外部/Esc 关闭,可解散。
    private func folderOverlay(_ folderID: String) -> some View {
        ZStack {
            Color.black.opacity(0.35)
                .contentShape(Rectangle())
                .onTapGesture { state.closeFolder() }   // 点击外部空白关闭

            VStack(spacing: 14) {
                FolderTitleField(folderID: folderID)

                // 成员多时可滚动,保证标题与解散按钮始终可达
                ScrollView {
                    let members = store.folderItems(folderID)
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 16),
                                             count: min(5, max(members.count, 1))),
                              spacing: 22) {
                        ForEach(members) { app in
                            appCell(app, handlesTap: false)
                                .opacity(app.id == panelDragApp?.id ? 0.35 : 1)
                                .highPriorityGesture(panelDragGesture(app))   // 直接拖出文件夹
                        }
                    }
                    .padding(.horizontal, 34)
                    .padding(.vertical, 6)
                }
                .frame(maxHeight: 520)
                .fixedSize(horizontal: false, vertical: true)

                Button("解散文件夹") {
                    store.dissolveFolder(folderID)
                    state.closeFolder()
                }
                .buttonStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .padding(.bottom, 20)
            }
            .padding(.top, 8)
            .frame(maxWidth: 720)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 26))
            .shadow(color: .black.opacity(0.3), radius: 30, y: 10)
            .background(
                GeometryReader { g in
                    Color.clear.preference(key: PanelFrameKey.self,
                                           value: g.frame(in: .global))
                }
            )
        }
        .onPreferenceChange(PanelFrameKey.self) { frame in
            if frame != .zero { panelFrame = frame }
        }
    }

    /// 从文件夹面板内拖出:指针越出面板边界 → 面板隐去(视图保留),转入网格拖拽管线。
    private func panelDragGesture(_ app: AppItem) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { value in
                guard !AppState.shared.dragInhibited else { return }
                if panelDragApp == nil {
                    panelDragApp = app
                    AppState.shared.isDragging = true
                }
                updatePanelDragLocation(value.location)

                if !folderPanelHidden {
                    // 仍在面板内:只跟随浮动图标
                    guard panelFrame != .zero, !panelFrame.contains(value.location) else { return }
                    // 越出边界:面板隐去,接入网格拖拽管线(跳过起拖格保护)
                    folderPanelHidden = true
                    if state.viewMode == .scrolling {
                        prepareDragGrid(store.pages.flatMap { $0 })
                        updatePanelScrollingTarget(at: value.location, source: app)
                        return
                    }
                    draggingEntry = .app(app)
                    dragOrigin = nil
                    hasLeftOrigin = true
                }
                if state.viewMode == .scrolling {
                    updatePanelScrollingTarget(at: value.location, source: app)
                    return
                }
                updatePagingDragLocation(CGPoint(x: value.location.x - pagingAreaFrame.minX,
                                                 y: value.location.y - pagingAreaFrame.minY))
                evaluateDragTarget()
                handleEdgeHover()
            }
            .onEnded { drag in
                AppState.shared.dragInhibited = false
                let didLeavePanel = folderPanelHidden
                if didLeavePanel {
                    if state.viewMode == .scrolling {
                        // Keep the anchor already shown by the insertion marker. Only
                        // resolve at release when no drag update produced a target.
                        if panelScrollingTarget == nil {
                            updatePanelScrollingTarget(at: drag.location, source: app)
                        }
                        commitPanelScrollingDrag(app)
                        state.closeFolder()
                        return
                    }
                    updatePagingDragLocation(CGPoint(x: drag.location.x - pagingAreaFrame.minX,
                                                           y: drag.location.y - pagingAreaFrame.minY))
                    evaluateDragTarget()
                    commitDrag()                     // 含 finishDrag(清 panel 状态)
                    state.closeFolder()              // 拖出后关闭面板(可能已自动解散)
                } else {
                    let shouldLaunch = hypot(drag.translation.width,
                                             drag.translation.height) < 3
                    AppState.shared.dragInhibited = false
                    panelDragApp = nil
                    AppState.shared.isDragging = false
                    if shouldLaunch { launch(app) }
                }
            }
    }

    private func updatePanelScrollingTarget(at location: CGPoint, source: AppItem) {
        guard let (id, nearestFrame) = dragGrid.nearest(location),
              let target = dragEntries[id] else {
            waitForMerge(nil)
            panelScrollingTarget = nil
            scrollingDropTargetID = nil
            return
        }

        let local = CGPoint(x: location.x - nearestFrame.minX,
                            y: location.y - nearestFrame.minY)
        var zone = scrollingDropZone(at: local,
                                     size: nearestFrame.size,
                                     source: .app(source))
        if zone == .group {
            waitForMerge(target.id) {
                guard panelDragApp?.id == source.id else { return }
                panelScrollingTarget = ScrollingDropTarget(entryID: target.id, zone: .group)
                scrollingDropTargetID = target.id
                scrollingPreviewEntries = scrollingPreview(source: .app(source), target: target, zone: .group)
            }
            if scrollingDropTargetID == target.id { return }
            zone = location.x < nearestFrame.midX ? .before : .after
        } else {
            waitForMerge(nil)
        }
        let next = ScrollingDropTarget(entryID: target.id, zone: zone)
        guard next != panelScrollingTarget else { return }
        panelScrollingTarget = next
        scrollingDropTargetID = zone == .group ? target.id : nil
        scrollingPreviewEntries = scrollingPreview(source: .app(source),
                                                    target: target,
                                                    zone: zone)
    }

    private func commitPanelScrollingDrag(_ app: AppItem) {
        waitForMerge(nil)
        let source = PageEntry.app(app)
        if let targetInfo = panelScrollingTarget,
           let target = store.pages.flatMap({ $0 }).first(where: { $0.id == targetInfo.entryID }) {
            // 与网格内拖动一致：预览位与落盘位重合，关掉动画直接对齐。
            withTransaction(Transaction(animation: nil)) {
                scrollingPreviewEntries = nil
                scrollingDragBaseEntries = nil
                performScrollingDrop(source: source, onto: target, zone: targetInfo.zone)
            }
        }
        dragEntries = [:]
        dragGrid = DragGridIndex()
        scrollingDragBaseEntries = nil
        panelDragApp = nil
        panelScrollingTarget = nil
        scrollingDropTargetID = nil
        scrollingPreviewEntries = nil
        folderPanelHidden = false
        AppState.shared.isDragging = false
    }

    /// 文件夹标题:点击即改名(还原 LaunchPoint:点展开后的标题重命名)。
    /// 回车或面板关闭(点外部/Esc)都会提交,不丢输入。
    private struct FolderTitleField: View {
        let folderID: String
        @State private var name: String = ""
        @State private var original: String = ""
        @FocusState private var editing: Bool

        var body: some View {
            TextField("未命名文件夹", text: $name)
                .textFieldStyle(.plain)
                .multilineTextAlignment(.center)
                .font(.system(size: 18, weight: .medium))
                .focused($editing)
                .frame(maxWidth: 300)
                .padding(.top, 22)
                .onAppear {
                    name = LayoutStore.shared.folderName(folderID)
                    original = name
                }
                // 改名中把按键让给输入框(全局按键监听据此放行)
                .onChange(of: editing) { _, isEditing in
                    AppState.shared.folderTitleEditing = isEditing
                }
                .onSubmit { commit() }
                .onDisappear {
                    commit()
                    AppState.shared.folderTitleEditing = false
                }
        }

        private func commit() {
            guard name != original else { return }
            LayoutStore.shared.renameFolder(folderID, to: name)
            original = name
        }
    }

    // MARK: - 图标拖拽排序

    private func iconDragGesture(_ entry: PageEntry) -> some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .global)
            .onChanged { value in
                guard state.effectiveQuery.isEmpty,
                      state.openFolderID == nil else { return }   // 搜索态/文件夹展开不排序
                dragChanged(entry, value)
            }
            .onEnded { value in
                guard draggingEntry?.id == entry.id, !AppState.shared.dragInhibited else {
                    finishDrag()
                    return
                }
                if hypot(value.translation.width, value.translation.height) < 3 {
                    finishDrag()
                    activate(entry)
                } else {
                    // Commit the target that was actually shown to the user.
                    // SwiftUI can deliver a slightly shifted final location in
                    // onEnded; recalculating here made the item land one slot
                    // before the visible insertion marker.
                    if dropTarget == nil {
                        updatePagingDragLocation(CGPoint(x: value.location.x - pagingAreaFrame.minX,
                                                               y: value.location.y - pagingAreaFrame.minY))
                        evaluateDragTarget()
                    }
                    commitDrag()
                }
            }
    }

    private func activate(_ entry: PageEntry) {
        switch entry {
        case .app(let app):
            launch(app)
        case .folder(let info):
            state.openFolder(info.id)
        }
    }

    private func dragChanged(_ entry: PageEntry, _ value: DragGesture.Value) {
        guard !AppState.shared.dragInhibited else { return }   // 本次按住已被 Esc 取消
        let location = CGPoint(x: value.location.x - pagingAreaFrame.minX,
                               y: value.location.y - pagingAreaFrame.minY)
        if draggingEntry == nil {
            let start = CGPoint(x: value.startLocation.x - pagingAreaFrame.minX,
                                y: value.startLocation.y - pagingAreaFrame.minY)
            if store.pages.indices.contains(state.currentPage),
               let index = store.pages[state.currentPage].firstIndex(where: { $0.id == entry.id }) {
                let center = CGPoint(
                    x: gridLeadingX(pageWidth: containerWidth) + CGFloat(index % gridColumnCount)
                        * (gridCellWidth + gridColumnSpacing) + gridCellWidth / 2,
                    y: Self.gridTop + CGFloat(index / gridColumnCount)
                        * (gridCellHeight + gridRowSpacing) + gridCellHeight / 2)
                dragGrabOffset = CGSize(width: start.x - center.x, height: start.y - center.y)
            } else { dragGrabOffset = .zero }
            draggingEntry = entry
            dragBasePages = basePagesWithoutDragged(entry)
            hoveredEntryID = nil
            AppState.shared.isDragging = true
            hasLeftOrigin = false
            // 记录起拖格:指针未离开它之前不判定任何落点("拿起放回"必须是无操作)
            let xInPage = location.x   // 起拖时必然在当前可见页
            if let cell = cellIndex(xInPage: xInPage, y: location.y) {
                dragOrigin = OriginCell(page: state.currentPage, cell: cell)
            } else {
                dragOrigin = nil
            }
        }
        updatePagingDragLocation(location)
        evaluateDragTarget()
        handleEdgeHover()
    }

    /// 指针所在格序(不带中心区约束);出界返回 nil。
    private func cellIndex(xInPage: CGFloat, y: CGFloat) -> Int? {
        let cols = gridColumnCount
        let pitch = gridCellWidth + gridColumnSpacing
        let xInGrid = xInPage - gridLeadingX(pageWidth: containerWidth)
        let col = Int(floor(xInGrid / pitch))
        guard col >= 0, col < cols else { return nil }
        let fracX = xInGrid - CGFloat(col) * pitch
        guard fracX >= 0, fracX <= gridCellWidth else { return nil }
        let rowPitch = gridCellHeight + gridRowSpacing
        let row = Int(floor((y - Self.gridTop) / rowPitch))
        guard row >= 0, row < gridRowCount else { return nil }
        return row * cols + col
    }

    /// 移除被拖条目后的基准布局(末尾带承接空页)。
    private func basePagesWithoutDragged(_ entry: PageEntry) -> [[PageEntry]] {
        var base = store.pages
        base.append([])
        for i in base.indices {
            base[i].removeAll { $0.id == entry.id }
        }
        return base
    }

    /// 由指针位置 + 当前页码推算落点(插入 / 建夹 / 入夹)并刷新预览。
    /// 纯数学推导,不依赖运行时测量的水平几何。文件夹图块只走插入,不参与建夹/入夹。
    private func evaluateDragTarget() {
        guard let entry = draggingEntry, containerWidth > 0 else { return }
        let width = containerWidth
        let contentX = dragLocation.x + CGFloat(state.currentPage) * width
        var pageIndex = Int(floor(contentX / width))
        pageIndex = min(max(pageIndex, 0), store.pages.count)   // 末尾允许承接新页
        let xInPage = contentX - CGFloat(pageIndex) * width

        // "拿起放回"保护:指针未离开起拖格之前不判定落点,松手即无操作
        if !hasLeftOrigin {
            let current = cellIndex(xInPage: xInPage, y: dragLocation.y)
                .map { OriginCell(page: pageIndex, cell: $0) }
            if let origin = dragOrigin, current == origin {
                return
            }
            hasLeftOrigin = true
        }

        let base = dragBasePages ?? basePagesWithoutDragged(entry)

        // 悬停在某条目中心区 → 建夹(应用)或入夹(文件夹);仅应用可触发
        if case .app = entry,
           pageIndex < store.pages.count,
           let hit = ontoHit(xInPage: xInPage, y: dragLocation.y, entries: store.pages[pageIndex]),
           hit.id != entry.id {
            waitForMerge(hit.id) {
                guard draggingEntry?.id == entry.id else { return }
                setDropTarget(.onto(page: pageIndex, entryID: hit.id), entry: entry, base: base)
            }
            if ontoHighlightID == hit.id { return }
        } else {
            waitForMerge(nil)
        }

        if pageIndex < store.pages.count,
           let index = cellIndex(xInPage: xInPage, y: dragLocation.y),
           index < store.pages[pageIndex].count,
           store.pages[pageIndex][index].id == entry.id {
            dropTarget = nil
            if previewPages != nil {
                previewPages = nil
                pagedPreviewSlots = [:]
            }
            return
        }

        let visibleSlot = insertionSlot(xInPage: xInPage, y: dragLocation.y)
        let displayed = pageIndex < store.pages.count ? store.pages[pageIndex] : []
        let slot = displayed.prefix(visibleSlot).filter { $0.id != entry.id }.count
        setDropTarget(.insert(page: pageIndex, slot: slot), entry: entry, base: base)
    }

    /// 指针是否悬停在条目的中心区(横向中央 56%、纵向中央 76%)。
    private func ontoHit(xInPage: CGFloat, y: CGFloat, entries: [PageEntry]) -> PageEntry? {
        let cols = gridColumnCount
        let colWidth = gridCellWidth
        let pitch = colWidth + gridColumnSpacing
        let xInGrid = xInPage - gridLeadingX(pageWidth: containerWidth)
        let col = Int(floor(xInGrid / pitch))
        guard col >= 0, col < cols else { return nil }
        let fracX = xInGrid - CGFloat(col) * pitch
        guard fracX > colWidth * 0.22, fracX < colWidth * 0.78 else { return nil }

        let rowPitch = gridCellHeight + gridRowSpacing
        let yInGrid = y - Self.gridTop
        let row = Int(floor(yInGrid / rowPitch))
        guard row >= 0, row < gridRowCount else { return nil }
        let fracY = yInGrid - CGFloat(row) * rowPitch
        guard fracY > gridCellHeight * 0.12,
              fracY < gridCellHeight * 0.88 else { return nil }

        let index = row * cols + col
        return index < entries.count ? entries[index] : nil
    }

    /// 网格插入槽位:指针越过某格中心 → 插到其后。
    private func insertionSlot(xInPage: CGFloat, y: CGFloat) -> Int {
        let cols = gridColumnCount
        let colWidth = gridCellWidth
        let pitch = colWidth + gridColumnSpacing

        let xInGrid = xInPage - gridLeadingX(pageWidth: containerWidth)
        var col = Int(floor((xInGrid - colWidth / 2) / pitch)) + 1
        col = min(max(col, 0), cols)

        let rowPitch = gridCellHeight + gridRowSpacing
        var row = Int(floor((y - Self.gridTop) / rowPitch))
        row = min(max(row, 0), gridRowCount - 1)

        return row * cols + col
    }

    /// 更新落点与预览。insert → 实时让位;onto → 收拢空位、目标放大。
    private func setDropTarget(_ target: DropTarget, entry: PageEntry, base: [[PageEntry]]) {
        guard target != dropTarget else { return }
        dropTarget = target
        var preview = base
        switch target {
        case .insert(let page, let slot):
            while preview.count <= page { preview.append([]) }
            preview[page].insert(entry, at: min(max(slot, 0), preview[page].count))
            let capacity = max(1, gridColumnCount * gridRowCount)
            var pageIndex = page
            while pageIndex < preview.count {
                while preview[pageIndex].count > capacity {
                    let overflow = preview[pageIndex].removeLast()
                    if pageIndex + 1 == preview.count { preview.append([]) }
                    preview[pageIndex + 1].insert(overflow, at: 0)
                }
                pageIndex += 1
            }
        case .onto:
            // 同上：保留源图标在原位，避免目标中心区的反馈重建源视图。
            preview = store.pages
        }
        while preview.count > 1, preview.last?.isEmpty == true,
              preview.count > store.pages.count + 1 {
            preview.removeLast()
        }
        previewPages = preview
        var slots: [String: PreviewSlot] = [:]
        slots.reserveCapacity(preview.reduce(0) { $0 + $1.count })
        for (page, entries) in preview.enumerated() {
            for (slot, item) in entries.enumerated() {
                slots[item.id] = PreviewSlot(page: page, slot: slot)
            }
        }
        pagedPreviewSlots = slots
    }

    /// 拖到页面左右边缘短暂停留后自动翻页；停在边缘可连续跨页。
    private func handleEdgeHover() {
        let direction = edgeDirection()
        // 稳定状态直接返回：原来每帧都会 cancel 一次定时器并赋值，
        // 指针在网格中间反复拖动时这些全是白做的。
        guard direction != edgeFlipDirection else { return }
        edgeFlipWork?.cancel()
        edgeFlipWork = nil
        edgeFlipDirection = direction
        guard direction != 0 else { return }
        flipDraggedPage(direction)
        scheduleEdgeFlip(direction)
    }

    private func edgeDirection() -> Int {
        guard containerWidth > 0 else { return 0 }
        if dragLocation.x < Self.edgeMargin { return -1 }
        if dragLocation.x > containerWidth - Self.edgeMargin { return 1 }
        return 0
    }

    private func scheduleEdgeFlip(_ direction: Int) {
        let work = DispatchWorkItem {
            edgeFlipWork = nil
            guard draggingEntry != nil, edgeDirection() == direction else { return }
            flipDraggedPage(direction)
            let next = edgeDirection()
            if next != 0 { scheduleEdgeFlip(next) }   // 停在边缘 → 连续翻页
        }
        edgeFlipWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.24, execute: work)
    }

    private func flipDraggedPage(_ direction: Int) {
        guard draggingEntry != nil else { return }
        let lastPage = max(0, displayPages.count - 1)
        let destination = min(max(state.currentPage + direction, 0), lastPage)
        if destination != state.currentPage {
            state.currentPage = destination
        }
        evaluateDragTarget()
    }

    private func commitDrag() {
        AppState.shared.dragInhibited = false    // 一次按住结束
        if let entry = draggingEntry, let target = dropTarget {
            // 与连续网格一致：先关掉预览与位移动画，再落盘，避免松手时二次位移。
            // 预览顺序要在清空前取一份，保证落盘结果与用户看到的槽位一致。
            let previewSnapshot = previewPages
            withTransaction(Transaction(animation: nil)) {
                previewPages = nil
                pagedPreviewSlots = [:]
                dragBasePages = nil
                switch target {
                case .insert(let page, let slot):
                    if let previewSnapshot {
                        store.moveEntryToMatchPreview(entry.id, preview: previewSnapshot)
                    } else {
                        store.moveEntry(entry.id, toPage: page, slot: slot)
                    }
                case .onto(_, let targetID):
                    // 只有拖应用才会产生 onto 落点(evaluateDragTarget 保证)
                    if case .app(let app) = entry {
                        if store.isFolderID(targetID) {
                            store.addToFolder(app.id, folderID: targetID)
                        } else if targetID != app.id {
                            store.createFolder(dragging: app.id,
                                               onto: targetID,
                                               name: "未命名文件夹")
                        }
                    }
                }
            }
        }
        finishDrag()
    }

    /// 结束/取消拖拽:清空拖拽状态;未落盘的预览弹回真实布局;页码防越界(承接页可能消失)。
    private func finishDrag() {
        waitForMerge(nil)
        edgeFlipWork?.cancel()
        edgeFlipWork = nil
        edgeFlipDirection = 0
        draggingEntry = nil
        dragGrabOffset = .zero
        dropTarget = nil
        previewPages = nil
        pagedPreviewSlots = [:]
        dragBasePages = nil
        dragOrigin = nil
        hasLeftOrigin = false
        panelDragApp = nil
        panelScrollingTarget = nil
        scrollingDropTargetID = nil
        scrollingPreviewEntries = nil
        folderPanelHidden = false
        finishVerticalDrag()
        AppState.shared.isDragging = false
        state.currentPage = min(state.currentPage, max(0, store.pages.count - 1))
    }

    @ViewBuilder
    private func floatingIcon(_ entry: PageEntry) -> some View {
        Group {
            switch entry {
            case .app(let app):
                VStack(spacing: 8) {
                    Image(nsImage: app.icon)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: gridIconSize, height: gridIconSize)
                    if state.viewMode != .scrolling {
                        Text(app.displayName)
                            .font(.system(size: gridLabelFontSize))
                            .lineLimit(1)
                            .frame(maxWidth: gridLabelWidth)
                    }
                }
            case .folder(let info):
                VStack(spacing: 8) {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 6),
                                        GridItem(.flexible(), spacing: 6)], spacing: 6) {
                        ForEach(0..<4, id: \.self) { i in
                            if i < info.preview.count {
                                Image(nsImage: info.preview[i].icon)
                                    .resizable()
                                    .frame(width: gridIconSize * 0.34,
                                           height: gridIconSize * 0.34)
                                    .clipShape(RoundedRectangle(cornerRadius: 5))
                            } else {
                                Color.clear.frame(width: gridIconSize * 0.34,
                                                  height: gridIconSize * 0.34)
                            }
                        }
                    }
                    .padding(8)
                    .frame(width: gridIconSize, height: gridIconSize)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                    if state.viewMode != .scrolling {
                        Text(info.name.isEmpty ? "未命名文件夹" : info.name)
                            .font(.system(size: gridLabelFontSize))
                            .lineLimit(1)
                            .frame(maxWidth: gridLabelWidth)
                    }
                }
            }
        }
        .frame(width: gridCellWidth, height: gridCellHeight)
        .scaleEffect(reduceMotion ? 1 : 1.045)
        .shadow(color: .black.opacity(0.26), radius: 12, y: 6)
    }

    /// 单元格:普通视图 + TapGesture 启动。
    /// 不能用 Button:macOS 上 Button 的按压手势会把外层 DragGesture 的回调
    /// 全部推迟到松手时一次性爆发,实时拖拽彻底失效(已实测证实)。
    @ViewBuilder
    private func appCell(_ app: AppItem, handlesTap: Bool = true) -> some View {
        let cell = VStack(spacing: 8) {
            ZStack(alignment: .topTrailing) {
                Image(nsImage: app.icon)
                    .resizable()
                    .interpolation(.medium)
                    .frame(width: gridIconSize, height: gridIconSize)
                if store.isFavorite(app.id) {
                    Image(systemName: "star.fill")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.yellow)
                        .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                        .padding(3)
                        .allowsHitTesting(false)
                }
            }
            .frame(width: gridIconSize, height: gridIconSize)
            Text(app.displayName)
                .font(.system(size: gridLabelFontSize))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: gridLabelWidth)
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 6)
        .background(
            // 键盘高亮:圆角浅底,与原生选中态一致
            RoundedRectangle(cornerRadius: 16)
                .fill(app.id == state.highlightedAppID
                      ? AppTheme.blue.opacity(0.34)
                      : AppTheme.paper.opacity(hoveredEntryID == app.id ? 0.16 : 0))
        )
        .scaleEffect(cellScale(for: app.id))
        .shadow(color: .black.opacity(hoveredEntryID == app.id ? 0.24 : 0),
                radius: hoveredEntryID == app.id ? 12 : 0,
                y: hoveredEntryID == app.id ? 5 : 0)
        .zIndex(hoveredEntryID == app.id ? 2 : 0)
        .contentShape(Rectangle())
        .onHover { inside in
            guard !AppState.shared.isDragging else { return }
            hoveredEntryID = inside ? app.id : nil
        }
        .animation(AppState.shared.isDragging
                   ? nil : DragMotion.hover,
                   value: cellScale(for: app.id))
        .contextMenu { appContextMenu(app) }
        if handlesTap {
            cell.onTapGesture { launch(app) }
        } else {
            cell
        }
    }

    private func cellScale(for entryID: String) -> CGFloat {
        guard !AppState.shared.isDragging else { return 1 }
        if hoveredEntryID == entryID { return 1.075 }
        if state.highlightedAppID == entryID { return 1.035 }
        return 1
    }

    // MARK: - 页码圆点

    private var pageDots: some View {
        HStack(spacing: 10) {
            ForEach(displayPages.indices, id: \.self) { index in
                Circle()
                    .fill(index == state.currentPage
                          ? AppTheme.blue
                          : AppTheme.paper.opacity(0.42))
                    .frame(width: 7, height: 7)
                    .contentShape(Circle().scale(2.2))   // 扩大点击热区
                    .onTapGesture {
                        state.highlightedAppID = nil     // 手动跳页,旧高亮失效
                        guard index != state.currentPage else { return }
                        withAnimation(.interactiveSpring(response: 0.29,
                                                         dampingFraction: 0.92,
                                                         blendDuration: 0.05)) {
                            state.currentPage = index
                        }
                    }
            }
        }
        .padding(.bottom, 26)
    }

    // MARK: - 搜索结果(扁平网格)

    @ViewBuilder
    private var favoritesGrid: some View {
        let favorites = store.favoriteItems()
        if favorites.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "star")
                    .font(.system(size: 34))
                    .foregroundStyle(.secondary)
                Text("还没有收藏应用")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                Text("在应用上右键即可收藏置顶")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVGrid(columns: gridColumns, spacing: 30) {
                    ForEach(favorites) { app in
                        appCell(app).id(app.id)
                    }
                }
                .padding(.horizontal, 60)
                .padding(.bottom, 60)
            }
        }
    }

    private var searchResults: some View {
        let matches = filtered
        return Group {
            if matches.isEmpty {
                // 无结果时给出明确反馈,避免整片空白看起来像应用全部消失
                VStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 34))
                        .foregroundStyle(.secondary)
                    Text("未找到“\(state.effectiveQuery)”")
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // ScrollViewReader:键盘高亮移动时自动滚动到可见区域中央(功能清单要求)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVGrid(columns: gridColumns, spacing: 30) {
                            ForEach(matches) { app in
                                appCell(app).id(app.id)
                            }
                        }
                        .padding(.horizontal, 60)
                        .padding(.bottom, 60)
                    }
                    .onChange(of: state.highlightedAppID) { _, id in
                        if let id {
                            withAnimation(.easeOut(duration: 0.15)) {
                                proxy.scrollTo(id, anchor: .center)
                            }
                        }
                    }
                }
            }
        }
    }

    private func launch(_ app: AppItem) {
        withAnimation(.easeOut(duration: 0.12)) {
            launchingAppName = app.displayName
        }
        AppUsageStore.shared.record(appID: app.id)
        AppActions.launch(app.url)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
            dismiss()
            launchingAppName = nil
        }
    }
}

/// 应用简介面板:图标、名称、版本、Bundle ID、大小、修改日期、位置。
struct AppInfoPanel: View {
    let app: AppItem
    @Environment(\.dismiss) private var dismissSheet
    @State private var sizeText = "计算中…"

    var body: some View {
        VStack(spacing: 14) {
            Image(nsImage: app.icon)
                .resizable()
                .interpolation(.high)
                .frame(width: 64, height: 64)
            Text(app.displayName)
                .font(.title3.weight(.semibold))
            if app.alias != nil {
                Text("原名:\(app.name)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Divider()

            VStack(spacing: 8) {
                infoRow("版本", AppActions.versionString(of: app.url) ?? "—")
                infoRow("Bundle ID", app.bundleID ?? "—")
                infoRow("大小", sizeText)
                infoRow("修改日期", AppActions.modifiedDate(of: app.url)
                    .map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "—")
                infoRow("位置", app.url.deletingLastPathComponent().path)
            }

            Divider()

            HStack {
                Spacer()
                Button("关闭") { dismissSheet() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 400)
        .task {
            // 目录遍历较慢,后台计算
            let appURL = app.url
            let bytes = await Task.detached(priority: .utility) {
                AppActions.size(of: appURL)
            }.value
            sizeText = AppActions.formatBytes(bytes)
        }
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(label)
                .foregroundStyle(.secondary)
                .frame(width: 76, alignment: .trailing)
            Text(value)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 12.5))
    }
}
