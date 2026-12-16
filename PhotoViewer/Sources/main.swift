import SwiftUI
import AppKit
import ImageIO
import UniformTypeIdentifiers

// MARK: - 지원 형식

/// macOS(ImageIO)가 읽을 수 있는 모든 이미지 형식: jpg, png, heic, heif, avif, webp, gif, tiff, bmp, raw(cr2/cr3/nef/arw/dng…), psd, jxl 등
let decodableTypes: [UTType] = ((CGImageSourceCopyTypeIdentifiers() as? [String]) ?? []).compactMap { UTType($0) }

private let extLock = NSLock()
nonisolated(unsafe) private var extCache: [String: Bool] = [:]

func isImageFile(_ url: URL) -> Bool {
    let ext = url.pathExtension.lowercased()
    if ext.isEmpty { return false }
    extLock.lock(); defer { extLock.unlock() }
    if let v = extCache[ext] { return v }
    var ok = false
    if let t = UTType(filenameExtension: ext) {
        ok = decodableTypes.contains { t.conforms(to: $0) }
    }
    extCache[ext] = ok
    return ok
}

func isDirectory(_ url: URL) -> Bool {
    (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        && !isPackage(url)
}

func isPackage(_ url: URL) -> Bool {
    (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) == true
}

// MARK: - 이미지 디코딩

struct ImageInfo {
    var width = 0
    var height = 0
    var fileSize: Int64 = 0
}

enum Decoder {
    static func info(_ url: URL) -> ImageInfo {
        var info = ImageInfo()
        info.fileSize = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return info }
        let w = (p[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let h = (p[kCGImagePropertyPixelHeight] as? Int) ?? 0
        let orient = (p[kCGImagePropertyOrientation] as? Int) ?? 1
        // 5~8은 90도 회전된 방향 → 가로세로 바꿈
        if orient >= 5 { info.width = h; info.height = w } else { info.width = w; info.height = h }
        return info
    }

    /// 화면 크기에 맞춰 디코딩 (EXIF 방향 적용)
    static func image(_ url: URL, maxPixel: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    /// 목록용 작은 썸네일 (파일에 들어 있는 썸네일이 있으면 그걸 씀 → 빠름)
    static func thumbnail(_ url: URL) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 160,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }
}

let thumbCache: NSCache<NSURL, CGImage> = { let c = NSCache<NSURL, CGImage>(); c.countLimit = 3000; return c }()

func loadThumbnail(_ url: URL) async -> CGImage? {
    if let t = thumbCache.object(forKey: url as NSURL) { return t }
    let t = await Task.detached(priority: .utility) { Decoder.thumbnail(url) }.value
    if let t { thumbCache.setObject(t, forKey: url as NSURL) }
    return t
}

// MARK: - 파일 목록 만들기

struct ScanResult {
    var items: [URL] = []
    var base: URL?
    var selected: URL?
    var title = ""
}

enum Scanner {
    static func images(in dir: URL, recursive: Bool) -> [URL] {
        var out: [URL] = []
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isPackageKey]
        if recursive {
            guard let en = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: keys,
                                                          options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
            for case let u as URL in en where isImageFile(u) {
                if (try? u.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { out.append(u) }
            }
        } else {
            let list = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys,
                                                                     options: [.skipsHiddenFiles])) ?? []
            out = list.filter { isImageFile($0) && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
        }
        return out
    }

    /// 폴더 → 그 안의 사진 전부 / 파일 하나 → 같은 폴더 사진 전부 + 그 파일 선택 / 파일 여러 개 → 그 파일들만
    static func collect(_ urls: [URL], recursive: Bool) -> ScanResult {
        var r = ScanResult()
        let dirs = urls.filter { isDirectory($0) }
        let files = urls.filter { !isDirectory($0) && isImageFile($0) }

        if dirs.isEmpty && files.count == 1 {
            let f = files[0]
            let parent = f.deletingLastPathComponent()
            r.items = images(in: parent, recursive: false)
            if !r.items.contains(f) { r.items.append(f) }
            r.base = parent
            r.selected = f
            r.title = parent.lastPathComponent
        } else {
            var set = Set<URL>()
            for d in dirs { for u in images(in: d, recursive: recursive) where set.insert(u.standardizedFileURL).inserted { r.items.append(u) } }
            for f in files where set.insert(f.standardizedFileURL).inserted { r.items.append(f) }
            if dirs.count == 1 && files.isEmpty {
                r.base = dirs[0]
                r.title = dirs[0].lastPathComponent
            } else {
                r.base = commonParent(urls)
                r.title = "항목 \(urls.count)개"
            }
        }
        // 이름 순 정렬 (숫자는 자연스럽게: 2 < 10). 하위 폴더는 폴더별로 묶임
        r.items.sort { a, b in
            let pa = a.deletingLastPathComponent().path, pb = b.deletingLastPathComponent().path
            if pa != pb { return pa.localizedStandardCompare(pb) == .orderedAscending }
            return a.lastPathComponent.localizedStandardCompare(b.lastPathComponent) == .orderedAscending
        }
        return r
    }

    static func commonParent(_ urls: [URL]) -> URL? {
        guard let first = urls.first else { return nil }
        var comps = first.deletingLastPathComponent().pathComponents
        for u in urls.dropFirst() {
            let c = u.deletingLastPathComponent().pathComponents
            var n = 0
            while n < min(comps.count, c.count) && comps[n] == c[n] { n += 1 }
            comps = Array(comps.prefix(n))
        }
        return comps.isEmpty ? nil : URL(fileURLWithPath: NSString.path(withComponents: comps))
    }
}

// MARK: - 뷰어 상태

@MainActor
final class Viewer: ObservableObject {
    static let shared = Viewer()

    @Published var items: [URL] = []
    @Published var index: Int?
    @Published var image: CGImage?
    @Published var info = ImageInfo()
    @Published var title = "사진 보기"
    @Published var scanning = false
    @Published var failed = false
    @Published var zoom: CGFloat = 1
    @Published var pan: CGSize = .zero
    @Published var includeSubfolders = UserDefaults.standard.object(forKey: "includeSubfolders") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(includeSubfolders, forKey: "includeSubfolders")
            if !sources.isEmpty { open(sources, keep: currentURL) }
        }
    }

    var base: URL?
    private var sources: [URL] = []
    private var loadTask: Task<Void, Never>?
    private var prefetchTask: Task<Void, Never>?
    private let cache: NSCache<NSURL, CGImage> = { let c = NSCache<NSURL, CGImage>(); c.countLimit = 8; c.totalCostLimit = 800 << 20; return c }()
    private var infoCache: [URL: ImageInfo] = [:]

    var currentURL: URL? { index.flatMap { items.indices.contains($0) ? items[$0] : nil } }

    /// 화면에서 쓸 최대 해상도 (가장 큰 모니터 기준)
    var maxPixel: Int {
        let s = NSScreen.screens.map { max($0.frame.width, $0.frame.height) * $0.backingScaleFactor }.max() ?? 3000
        return Int(max(4096, s))   // 확대해도 덜 흐리도록 최소 4096px
    }

    func open(_ urls: [URL], keep: URL? = nil) {
        guard !urls.isEmpty else { return }
        sources = urls
        scanning = true
        let recursive = includeSubfolders
        Task {
            let r = await Task.detached(priority: .userInitiated) { Scanner.collect(urls, recursive: recursive) }.value
            scanning = false
            items = r.items
            base = r.base
            title = r.title
            infoCache = [:]
            cache.removeAllObjects()
            let want = keep ?? r.selected
            let i = want.flatMap { w in items.firstIndex(of: w) } ?? (items.isEmpty ? nil : 0)
            index = nil
            select(i)
        }
    }

    func select(_ i: Int?) {
        guard i != index || image == nil else { return }
        index = i
        loadCurrent()
    }

    func step(_ d: Int) {
        guard !items.isEmpty else { return }
        let cur = index ?? (d > 0 ? -1 : items.count)
        let n = min(max(cur + d, 0), items.count - 1)
        if n == index { NSSound.beep(); return }
        select(n)
    }

    func goFirst() { if !items.isEmpty { select(0) } }
    func goLast() { if !items.isEmpty { select(items.count - 1) } }

    func zoomBy(_ f: CGFloat) { zoom = min(max(zoom * f, 1), 20); if zoom == 1 { pan = .zero } }
    func resetZoom() { zoom = 1; pan = .zero }

    private func loadCurrent() {
        loadTask?.cancel()
        prefetchTask?.cancel()
        resetZoom()
        failed = false
        guard let url = currentURL else { image = nil; info = ImageInfo(); return }

        if let c = cache.object(forKey: url as NSURL) {
            image = c
            info = infoCache[url] ?? info
            prefetch()
            return
        }
        // 고해상도를 읽는 동안 목록 썸네일을 먼저 보여 줌
        if let t = thumbCache.object(forKey: url as NSURL) { image = t }
        let maxPixel = self.maxPixel
        loadTask = Task {
            // 화살표를 꾹 누르고 있을 땐 지나가는 사진은 읽지 않음
            try? await Task.sleep(for: .milliseconds(25))
            if Task.isCancelled { return }
            let inf = await Task.detached(priority: .userInitiated) { Decoder.info(url) }.value
            if Task.isCancelled { return }
            info = inf
            infoCache[url] = inf
            let img = await Task.detached(priority: .userInitiated) { Decoder.image(url, maxPixel: maxPixel) }.value
            if Task.isCancelled || currentURL != url { return }
            if let img {
                cache.setObject(img, forKey: url as NSURL, cost: img.bytesPerRow * img.height)
                image = img
            } else {
                image = nil
                failed = true
            }
            prefetch()
        }
    }

    /// 다음/이전 사진을 미리 읽어 둠
    private func prefetch() {
        guard let i = index else { return }
        let targets = [i + 1, i - 1, i + 2].filter { items.indices.contains($0) }.map { items[$0] }
        let maxPixel = self.maxPixel
        prefetchTask = Task {
            try? await Task.sleep(for: .milliseconds(60))
            for u in targets {
                if Task.isCancelled { return }
                if cache.object(forKey: u as NSURL) != nil { continue }
                let (inf, img) = await Task.detached(priority: .utility) {
                    (Decoder.info(u), Decoder.image(u, maxPixel: maxPixel))
                }.value
                infoCache[u] = inf
                if let img { cache.setObject(img, forKey: u as NSURL, cost: img.bytesPerRow * img.height) }
            }
        }
    }

    func showInFinder() {
        guard let u = currentURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([u])
    }

    func trashCurrent() {
        guard let i = index, let u = currentURL else { return }
        do {
            try FileManager.default.trashItem(at: u, resultingItemURL: nil)
        } catch {
            NSSound.beep(); return
        }
        cache.removeObject(forKey: u as NSURL)
        thumbCache.removeObject(forKey: u as NSURL)
        items.remove(at: i)
        index = nil
        select(items.isEmpty ? nil : min(i, items.count - 1))
    }

    func openPanel() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = true
        p.allowsMultipleSelection = true
        p.allowedContentTypes = [.image, .folder]
        p.message = "사진이 든 폴더나 사진 파일을 고르세요"
        if p.runModal() == .OK { open(p.urls) }
    }

    func subtitle(for url: URL) -> String? {
        guard let base else { return nil }
        let dir = url.deletingLastPathComponent().standardizedFileURL.path
        let b = base.standardizedFileURL.path
        if dir == b { return nil }
        if dir.hasPrefix(b + "/") { return String(dir.dropFirst(b.count + 1)) }
        return url.deletingLastPathComponent().lastPathComponent
    }
}

// MARK: - 키보드

/// 화살표 키는 포커스와 상관없이 항상 사진 이동에 씀
func installKeyMonitor() {
    NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
        if NSApp.modalWindow != nil || e.window is NSPanel { return e }
        let mods = e.modifierFlags.intersection([.command, .option, .control])
        guard mods.isEmpty else { return e }
        let code = e.keyCode, chars = e.charactersIgnoringModifiers ?? "", shift = e.modifierFlags.contains(.shift)
        let handled = MainActor.assumeIsolated { handleKey(code, chars, shift) }
        return handled ? nil : e
    }
}

@MainActor
func handleKey(_ code: UInt16, _ chars: String, _ shift: Bool) -> Bool {
    let v = Viewer.shared
    let win = NSApp.keyWindow
    switch code {
    case 123, 126: v.step(-1)                       // ← ↑
    case 124, 125: v.step(1)                        // → ↓
    case 49: v.step(shift ? -1 : 1)                 // 스페이스 (Shift+스페이스는 이전)
    case 116: v.step(-10)                           // Page Up
    case 121: v.step(10)                            // Page Down
    case 115: v.goFirst()                           // Home
    case 119: v.goLast()                            // End
    case 36, 76, 3: win?.toggleFullScreen(nil)      // Return / Enter / F: 전체 화면
    case 53:                                        // Esc
        if v.zoom != 1 { v.resetZoom() }
        else if win?.styleMask.contains(.fullScreen) == true { win?.toggleFullScreen(nil) }
        else { return false }
    default:
        switch chars {
        case "+", "=": v.zoomBy(1.25)
        case "-", "_": v.zoomBy(0.8)
        case "0": v.resetZoom()
        default: return false
        }
    }
    return true
}

// MARK: - 화면

struct ThumbRow: View {
    let url: URL
    let subtitle: String?
    @State private var thumb: CGImage?

    var body: some View {
        HStack(spacing: 8) {
            ZStack {
                Color.secondary.opacity(0.12)
                if let thumb {
                    Image(decorative: thumb, scale: 1).resizable().scaledToFill()
                }
            }
            .frame(width: 44, height: 44)
            .clipShape(RoundedRectangle(cornerRadius: 4))
            VStack(alignment: .leading, spacing: 2) {
                Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                if let subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                }
            }
        }
        .padding(.vertical, 1)
        .task(id: url) {
            if let t = thumbCache.object(forKey: url as NSURL) { thumb = t; return }
            thumb = nil
            // 빠르게 스크롤할 때 지나가는 줄은 건너뜀
            try? await Task.sleep(for: .milliseconds(40))
            if Task.isCancelled { return }
            thumb = await loadThumbnail(url)
        }
    }
}

struct ImagePane: View {
    @ObservedObject var v: Viewer
    @State private var panStart: CGSize = .zero
    @State private var zoomStart: CGFloat = 1

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color(white: 0.09)
                if let img = v.image {
                    let size = fittedSize(in: geo.size, image: img)
                    Image(decorative: img, scale: 1)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: size.width, height: size.height)
                        .scaleEffect(v.zoom)
                        .offset(v.pan)
                } else if v.failed {
                    Label("이 파일은 열 수 없어요", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                } else if v.items.isEmpty && !v.scanning {
                    VStack(spacing: 14) {
                        Image(systemName: "photo.on.rectangle.angled").font(.system(size: 56, weight: .light))
                        Text("사진 폴더나 파일을 여기로 끌어다 놓으세요").font(.title3)
                        Text("← → 키로 넘기기  ·  Return 전체 화면  ·  +/− 확대").font(.callout)
                        Button("열기…") { v.openPanel() }.padding(.top, 4)
                    }
                    .foregroundStyle(.secondary)
                }
                if v.scanning { ProgressView("사진 찾는 중…").controlSize(.large) }
            }
            .clipped()
            .contentShape(Rectangle())
            .gesture(
                MagnifyGesture()
                    .onChanged { g in
                        v.zoom = min(max(zoomStart * g.magnification, 1), 20)
                    }
                    .onEnded { _ in
                        zoomStart = v.zoom
                        if v.zoom == 1 { v.pan = .zero; panStart = .zero }
                    }
                    .simultaneously(with:
                        DragGesture(minimumDistance: 2)
                            .onChanged { g in
                                guard v.zoom > 1 else { return }
                                v.pan = CGSize(width: panStart.width + g.translation.width,
                                               height: panStart.height + g.translation.height)
                            }
                            .onEnded { _ in panStart = v.pan }
                    )
            )
            .onTapGesture(count: 2) {
                withAnimation(.easeOut(duration: 0.15)) {
                    if v.zoom > 1 { v.resetZoom() } else { v.zoom = 2.5 }
                }
            }
            .onChange(of: v.zoom) { _, z in
                zoomStart = z
                if z == 1 { panStart = .zero }
            }
            .onChange(of: v.pan) { _, p in panStart = p }
            .overlay(alignment: .bottom) { infoBar }
        }
    }

    /// 창에 맞추되, 작은 사진은 억지로 키우지 않음 (크기는 원본 해상도 기준)
    func fittedSize(in box: CGSize, image: CGImage) -> CGSize {
        let w = CGFloat(v.info.width > 0 ? v.info.width : image.width)
        let h = CGFloat(v.info.height > 0 ? v.info.height : image.height)
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let pw = w / scale, ph = h / scale   // 원본 픽셀 1:1 크기(포인트)
        let s = min(box.width / pw, box.height / ph, 1)
        return CGSize(width: pw * s, height: ph * s)
    }

    @ViewBuilder var infoBar: some View {
        if let url = v.currentURL, let i = v.index {
            HStack(spacing: 10) {
                Text(url.lastPathComponent).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                if v.info.width > 0 { Text("\(v.info.width) × \(v.info.height)") }
                if v.info.fileSize > 0 { Text(ByteCountFormatter.string(fromByteCount: v.info.fileSize, countStyle: .file)) }
                if v.zoom != 1 { Text("\(Int((v.zoom * 100).rounded()))%") }
                Text("\(i + 1) / \(v.items.count)").monospacedDigit()
            }
            .font(.callout)
            .foregroundStyle(.white.opacity(0.9))
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(.black.opacity(0.45), in: Capsule())
            .padding(.bottom, 12)
        }
    }
}

struct ContentView: View {
    @ObservedObject var v = Viewer.shared
    @State private var dropTargeted = false

    var body: some View {
        NavigationSplitView {
            ScrollViewReader { proxy in
                List(selection: Binding(get: { v.index }, set: { v.select($0) })) {
                    ForEach(Array(v.items.enumerated()), id: \.offset) { i, url in
                        ThumbRow(url: url, subtitle: v.subtitle(for: url))
                            .tag(Optional(i))
                            .id(i)
                            .contextMenu {
                                Button("Finder에서 보기") { v.select(i); v.showInFinder() }
                                Button("휴지통으로 이동") { v.select(i); v.trashCurrent() }
                            }
                    }
                }
                .onChange(of: v.index) { _, i in
                    if let i { proxy.scrollTo(i) }
                }
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 260, max: 500)
            .safeAreaInset(edge: .bottom) {
                Toggle("하위 폴더 포함", isOn: $v.includeSubfolders)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(.bar)
            }
        } detail: {
            ImagePane(v: v)
                .contextMenu {
                    if v.currentURL != nil {
                        Button("Finder에서 보기") { v.showInFinder() }
                        Button("휴지통으로 이동") { v.trashCurrent() }
                    }
                }
        }
        .navigationTitle(v.title)
        .navigationSubtitle(v.items.isEmpty ? "" : "사진 \(v.items.count)장")
        .toolbar {
            ToolbarItem {
                Button { v.openPanel() } label: { Label("열기", systemImage: "folder") }
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            Task {
                var urls: [URL] = []
                for p in providers {
                    if let u = await fileURL(from: p) { urls.append(u) }
                }
                v.open(urls)
            }
            return true
        }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.accentColor, lineWidth: 4)
                    .padding(6)
                    .allowsHitTesting(false)
            }
        }
        .frame(minWidth: 700, minHeight: 450)
    }

    func fileURL(from p: NSItemProvider) async -> URL? {
        await withCheckedContinuation { c in
            _ = p.loadObject(ofClass: URL.self) { u, _ in c.resume(returning: u) }
        }
    }
}

// MARK: - 앱

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ n: Notification) {
        installKeyMonitor()
        // 본 폴더/파일 경로를 '최근 사용 항목'에 남기지 않음 (예전 버전이 남긴 기록도 지움)
        NSDocumentController.shared.clearRecentDocuments(nil)
    }

    /// Dock 아이콘에 끌어다 놓기 / "다음으로 열기"
    func application(_ app: NSApplication, open urls: [URL]) {
        Task { @MainActor in Viewer.shared.open(urls) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }
}

@main
struct PhotoViewerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    var body: some Scene {
        Window("사진 보기", id: "main") {
            ContentView()
        }
        .defaultSize(width: 1280, height: 820)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("열기…") { Viewer.shared.openPanel() }
                    .keyboardShortcut("o")
            }
            CommandMenu("사진") {
                Button("Finder에서 보기") { Viewer.shared.showInFinder() }
                    .keyboardShortcut("r")
                Button("휴지통으로 이동") { Viewer.shared.trashCurrent() }
                    .keyboardShortcut(.delete)
                Divider()
                Button("처음 사진") { Viewer.shared.goFirst() }
                Button("마지막 사진") { Viewer.shared.goLast() }
            }
        }
    }
}
