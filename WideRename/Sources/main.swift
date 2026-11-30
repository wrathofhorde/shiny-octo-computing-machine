// Wide Rename — 사진/영상 파일 이름을 촬영 시각(YYYYMMDD_HHMMSS)으로 일괄 변경
import SwiftUI
import AppKit
import ImageIO
import AVFoundation
import UniformTypeIdentifiers

// MARK: - 모델

enum MediaKind: Sendable { case photo, video }

enum DateSource: String, Sendable {
    case exif = "EXIF"
    case video = "영상 메타데이터"
    case fileDate = "파일 날짜"
}

/// 촬영 시각. 시간대 변환 없이 "찍힌 곳의 벽시계 시각"을 그대로 보관한다.
struct Capture: Sendable {
    var stamp: String       // YYYYMMDD_HHMMSS
    var millis: String?     // "123" (없으면 nil)
    var source: DateSource
    var sortKey: String { stamp + (millis ?? "000") }
    var display: String {
        let s = Array(stamp)
        let d = "\(String(s[0..<4]))-\(String(s[4..<6]))-\(String(s[6..<8])) \(String(s[9..<11])):\(String(s[11..<13])):\(String(s[13..<15]))"
        return millis.map { d + ".\($0)" } ?? d
    }
}

enum ItemStatus: Equatable {
    case loading, ready, unchanged, noDate, excluded, done, failed(String)
}

struct FileItem: Identifiable {
    let id = UUID()
    var url: URL
    let kind: MediaKind
    var meta: Capture?          // 메타데이터에서 읽은 시각
    var fileDate: Capture?      // 파일 시스템 날짜 (대체용)
    var used: Capture?          // 실제로 이름에 쓰인 시각
    var newName: String?
    var enabled = true
    var status: ItemStatus = .loading

    var dir: URL { url.deletingLastPathComponent() }
    var stem: String { url.deletingPathExtension().lastPathComponent }
}

// MARK: - 파일 수집

enum FileCollector {
    static let photoExts: Set<String> = ["jpg", "jpeg", "heic", "heif", "png", "tif", "tiff", "gif", "webp", "avif",
                                         "dng", "cr2", "cr3", "nef", "nrw", "arw", "srf", "sr2", "raf", "orf", "rw2", "pef", "srw"]
    static let videoExts: Set<String> = ["mov", "mp4", "m4v", "3gp", "3g2"]

    static func kind(of url: URL) -> MediaKind? {
        let e = url.pathExtension.lowercased()
        if photoExts.contains(e) { return .photo }
        if videoExts.contains(e) { return .video }
        return nil
    }

    static func collect(_ urls: [URL], recursive: Bool) -> [URL] {
        let fm = FileManager.default
        var out: [URL] = []
        for url in urls {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                var opts: FileManager.DirectoryEnumerationOptions = [.skipsHiddenFiles, .skipsPackageDescendants]
                if !recursive { opts.insert(.skipsSubdirectoryDescendants) }
                guard let en = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey], options: opts) else { continue }
                for case let f as URL in en where kind(of: f) != nil {
                    if (try? f.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { out.append(f) }
                }
            } else if kind(of: url) != nil {
                out.append(url)
            }
        }
        return out.map { $0.standardizedFileURL }
    }
}

// MARK: - 메타데이터 읽기

enum MetadataReader {
    // "2025:11:30 10:10:10", "2025-11-30T10:10:10.123+0900" 등
    private static let stampRE = try! NSRegularExpression(
        pattern: #"^\s*(\d{4})[:\-/](\d{2})[:\-/](\d{2})[ T](\d{2}):(\d{2}):(\d{2})(?:[.,](\d+))?"#)

    static func parse(_ s: String, subsec: String?, source: DateSource) -> Capture? {
        let ns = s as NSString
        guard let m = stampRE.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return nil }
        func g(_ i: Int) -> String? {
            let r = m.range(at: i)
            return r.location == NSNotFound ? nil : ns.substring(with: r)
        }
        guard let y = g(1), let mo = g(2), let d = g(3), let h = g(4), let mi = g(5), let se = g(6),
              let yi = Int(y), (1971...2200).contains(yi),
              let moi = Int(mo), (1...12).contains(moi),
              let di = Int(d), (1...31).contains(di),
              let hi = Int(h), (0...23).contains(hi),
              let mii = Int(mi), (0...59).contains(mii),
              let sei = Int(se), (0...60).contains(sei) else { return nil }
        return Capture(stamp: "\(y)\(mo)\(d)_\(h)\(mi)\(se)", millis: millis(subsec ?? g(7)), source: source)
    }

    /// 서브초 문자열을 3자리 밀리초로 ("12" → "120", "123456" → "123")
    static func millis(_ s: String?) -> String? {
        guard let digits = s?.filter(\.isNumber), !digits.isEmpty else { return nil }
        return String((digits + "000").prefix(3))
    }

    static func capture(from date: Date, source: DateSource, withMillis: Bool) -> Capture? {
        let cal = Calendar(identifier: .gregorian)
        let c = cal.dateComponents(in: .current, from: date)
        guard let y = c.year, (1971...2200).contains(y) else { return nil }
        let stamp = String(format: "%04d%02d%02d_%02d%02d%02d", y, c.month!, c.day!, c.hour!, c.minute!, c.second!)
        let ms = Int((date.timeIntervalSince1970 * 1000).rounded(.down)) % 1000
        return Capture(stamp: stamp, millis: withMillis ? String(format: "%03d", ms) : nil, source: source)
    }

    static func read(_ url: URL, kind: MediaKind) async -> Capture? {
        switch kind {
        case .photo: return photo(url)
        case .video: return await video(url)
        }
    }

    static func photo(_ url: URL) -> Capture? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return nil }
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let candidates: [(Any?, Any?)] = [
            (exif[kCGImagePropertyExifDateTimeOriginal], exif[kCGImagePropertyExifSubsecTimeOriginal]),
            (exif[kCGImagePropertyExifDateTimeDigitized], exif[kCGImagePropertyExifSubsecTimeDigitized]),
            (tiff[kCGImagePropertyTIFFDateTime], exif[kCGImagePropertyExifSubsecTime]),
        ]
        for (d, s) in candidates {
            if let d = d as? String, let c = parse(d, subsec: s.map { "\($0)" }, source: .exif) { return c }
        }
        return nil
    }

    static func video(_ url: URL) async -> Capture? {
        let asset = AVURLAsset(url: url)
        // 아이폰 등: com.apple.quicktime.creationdate = 촬영지 현지 시각 + 시간대 ("2025-11-30T10:10:10+0900")
        var meta: [AVMetadataItem] = []
        for format in (try? await asset.load(.availableMetadataFormats)) ?? [] {
            meta += (try? await asset.loadMetadata(for: format)) ?? []
        }
        do {
            for item in AVMetadataItem.metadataItems(from: meta, filteredByIdentifier: .quickTimeMetadataCreationDate) {
                if let s = try? await item.load(.stringValue), let c = parse(s, subsec: nil, source: .video) { return c }
            }
        }
        // 그 밖의 카메라/안드로이드: 컨테이너 생성 시각(UTC) → 이 Mac의 시간대로 변환
        if let item = try? await asset.load(.creationDate) {
            if let s = try? await item.load(.stringValue), s.contains("T"), s.range(of: #"[+\-]\d{2}:?\d{2}$"#, options: .regularExpression) != nil,
               let c = parse(s, subsec: nil, source: .video) { return c }
            if let date = try? await item.load(.dateValue) { return capture(from: date, source: .video, withMillis: false) }
        }
        return nil
    }

    /// 생성일과 수정일 중 이른 쪽 (복사된 파일은 생성일이 복사 시각이 되므로)
    static func fileDate(_ url: URL) -> Capture? {
        guard let v = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey]) else { return nil }
        guard let date = [v.creationDate, v.contentModificationDate].compactMap({ $0 }).min() else { return nil }
        return capture(from: date, source: .fileDate, withMillis: true)
    }
}

// MARK: - 이름 계산 + 변경

@MainActor @Observable
final class Store {
    var items: [FileItem] = []
    var includeMillis = false { didSet { recompute() } }
    var useFileDateFallback = true { didSet { recompute() } }
    var includeSubfolders = true
    var loadingCount = 0
    var message: String?
    var undoLog: [(from: URL, to: URL)] = []   // 되돌리기용: 새 이름 → 원래 이름

    private var index: [UUID: Int] = [:]

    var readyCount: Int { items.filter { $0.status == .ready }.count }
    var noDateCount: Int { items.filter { $0.status == .noDate }.count }

    func item(_ id: UUID) -> FileItem? { index[id].map { items[$0] } }

    private func reindex() {
        index = Dictionary(uniqueKeysWithValues: items.enumerated().map { ($1.id, $0) })
    }

    // 파일 추가 → 메타데이터 병렬 읽기
    func add(_ urls: [URL]) async {
        let recursive = includeSubfolders
        let files = await Task.detached { FileCollector.collect(urls, recursive: recursive) }.value
        let existing = Set(items.map { $0.url.path })
        var seen = existing
        let new: [FileItem] = files.compactMap { url in
            guard !seen.contains(url.path), let k = FileCollector.kind(of: url) else { return nil }
            seen.insert(url.path)
            return FileItem(url: url, kind: k)
        }
        guard !new.isEmpty else {
            message = files.isEmpty ? "사진/영상 파일을 찾지 못했어요" : "이미 목록에 있는 파일이에요"
            return
        }
        message = nil
        items.append(contentsOf: new)
        reindex()
        loadingCount += new.count

        typealias Result = (UUID, Capture?, Capture?)
        await withTaskGroup(of: Result.self) { group in
            var pending = new.makeIterator()
            func enqueue() {
                guard let it = pending.next() else { return }
                let (id, url, kind) = (it.id, it.url, it.kind)
                group.addTask { (id, await MetadataReader.read(url, kind: kind), MetadataReader.fileDate(url)) }
            }
            for _ in 0..<8 { enqueue() }
            var buffer: [Result] = []
            for await r in group {
                buffer.append(r)
                enqueue()
                if buffer.count >= 100 { apply(buffer); buffer.removeAll() }
            }
            apply(buffer)
        }
        sortByDate()
        recompute()
    }

    private func apply(_ results: [(UUID, Capture?, Capture?)]) {
        for (id, meta, fd) in results {
            guard let i = index[id] else { continue }
            items[i].meta = meta
            items[i].fileDate = fd
            items[i].status = .ready
        }
        loadingCount -= results.count
    }

    private func sortByDate() {
        items.sort { a, b in
            let ka = (a.meta ?? a.fileDate)?.sortKey ?? "~", kb = (b.meta ?? b.fileDate)?.sortKey ?? "~"
            return ka != kb ? ka < kb : a.url.path.localizedStandardCompare(b.url.path) == .orderedAscending
        }
        reindex()
    }

    func remove(_ ids: Set<UUID>) {
        items.removeAll { ids.contains($0.id) }
        reindex()
        recompute()
    }

    func clear() {
        items.removeAll(); index.removeAll(); undoLog.removeAll(); message = nil
    }

    func setEnabled(_ id: UUID, _ on: Bool) {
        guard let i = index[id] else { return }
        items[i].enabled = on
        recompute()
    }

    /// 새 이름 계산.
    /// - 같은 폴더·같은 이름(확장자 제외)인 파일은 한 묶음 (Live Photo HEIC+MOV, RAW+JPG) → 같은 새 이름
    /// - 같은 초에 찍힌 묶음이 여럿이면(연사) 밀리초를 붙이고, 그래도 겹치면 -1, -2 …
    func recompute() {
        guard loadingCount == 0 else { return }
        struct Unit { var members: [Int]; var cap: Capture; var dir: URL; var currentStem: String; var stem = "" }

        var groups: [String: [Int]] = [:]
        var order: [String] = []
        for (i, it) in items.enumerated() {
            items[i].newName = nil
            items[i].used = nil
            guard it.enabled else { items[i].status = .excluded; continue }
            let key = it.dir.path + "/" + it.stem.lowercased()
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(i)
        }

        var units: [Unit] = []
        var staying: [URL: Set<String>] = [:]   // 폴더별로 이름이 그대로 남는 파일의 stem
        for key in order {
            let idx = groups[key]!
            let its = idx.map { items[$0] }
            let cap = its.first(where: { $0.kind == .photo && $0.meta != nil })?.meta
                ?? its.compactMap(\.meta).first
                ?? (useFileDateFallback ? its.compactMap(\.fileDate).min(by: { $0.sortKey < $1.sortKey }) : nil)
            guard let cap else {
                for i in idx { items[i].status = .noDate }
                continue
            }
            units.append(Unit(members: idx, cap: cap, dir: its[0].dir, currentStem: its[0].stem))
        }

        // 폴더 안에서 이름을 차지하고 있는 파일 (목록에 없거나, 이름이 안 바뀌는 파일)
        let movingPaths = Set(units.flatMap { $0.members.map { items[$0].url.path } })
        for dir in Set(units.map(\.dir)) {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
            staying[dir] = Set(names.filter { !movingPaths.contains(dir.appendingPathComponent($0).path) }
                .map { ($0 as NSString).deletingPathExtension.lowercased() })
        }

        let byDir = Dictionary(grouping: units.indices, by: { units[$0].dir })
        for (dir, uidx) in byDir {
            var taken = staying[dir] ?? []
            let perSecond = Dictionary(grouping: uidx, by: { units[$0].cap.stamp })
            var candidate: [Int: String] = [:]
            for u in uidx {
                let c = units[u].cap
                let burst = (perSecond[c.stamp]?.count ?? 0) > 1
                if includeMillis { candidate[u] = c.stamp + "_" + (c.millis ?? "000") }
                else if burst, let ms = c.millis { candidate[u] = c.stamp + "_" + ms }
                else { candidate[u] = c.stamp }
            }
            // 이미 원하는 이름인 묶음이 먼저 자리를 차지 (다시 돌려도 이름이 바뀌지 않도록)
            let sorted = uidx.sorted { a, b in
                let ka = units[a].currentStem == candidate[a]!, kb = units[b].currentStem == candidate[b]!
                if ka != kb { return ka }
                if units[a].cap.sortKey != units[b].cap.sortKey { return units[a].cap.sortKey < units[b].cap.sortKey }
                return units[a].currentStem.localizedStandardCompare(units[b].currentStem) == .orderedAscending
            }
            for u in sorted {
                let base = candidate[u]!
                var stem = base, n = 1
                while taken.contains(stem.lowercased()) { stem = "\(base)-\(n)"; n += 1 }
                taken.insert(stem.lowercased())
                units[u].stem = stem
            }
        }

        for unit in units {
            for i in unit.members {
                let ext = items[i].url.pathExtension
                let name = ext.isEmpty ? unit.stem : unit.stem + "." + ext
                items[i].newName = name
                items[i].used = unit.cap
                items[i].status = name == items[i].url.lastPathComponent ? .unchanged : .ready
            }
        }
    }

    /// 이름 변경 실행. 서로 이름을 맞바꾸는 경우를 위해, 다른 파일의 목표 이름을 차지한 파일은 먼저 임시 이름으로 옮긴다.
    func renameAll() {
        let jobs = items.indices.filter { items[$0].status == .ready }
            .map { (i: $0, from: items[$0].url, to: items[$0].dir.appendingPathComponent(items[$0].newName!)) }
        guard !jobs.isEmpty else { return }
        let results = Self.performMoves(jobs.map { ($0.from, $0.to) })
        var log: [(from: URL, to: URL)] = []
        var fails = 0
        for (job, err) in zip(jobs, results) {
            if let err {
                items[job.i].status = .failed(err); fails += 1
            } else {
                items[job.i].url = job.to
                items[job.i].status = .done
                log.append((job.to, job.from))
            }
        }
        undoLog = log
        message = fails == 0 ? "\(log.count)개 파일 이름을 바꿨어요" : "\(log.count)개 변경, \(fails)개 실패"
    }

    func undo() {
        let log = undoLog
        guard !log.isEmpty else { return }
        let results = Self.performMoves(log.map { ($0.from, $0.to) })
        let byPath = Dictionary(uniqueKeysWithValues: items.indices.map { (items[$0].url.path, $0) })
        var ok = 0
        for (entry, err) in zip(log, results) where err == nil {
            ok += 1
            if let i = byPath[entry.from.path] { items[i].url = entry.to }
        }
        undoLog.removeAll()
        recompute()
        message = ok == log.count ? "\(ok)개 파일을 원래 이름으로 되돌렸어요" : "\(ok)개 되돌림, \(log.count - ok)개 실패"
    }

    /// (원본, 목표) 목록을 옮긴다. 결과: 각 항목의 오류 메시지 (성공이면 nil)
    nonisolated static func performMoves(_ moves: [(URL, URL)]) -> [String?] {
        let fm = FileManager.default
        let key = { (u: URL) in u.path.lowercased() }   // APFS/exFAT 대소문자 무시
        let targets = Set(moves.map { key($0.1) })
        var current = moves.map(\.0)
        var results = [String?](repeating: nil, count: moves.count)

        // 1단계: 다른 파일의 목표 자리에 있는 파일을 임시 이름으로
        for (n, m) in moves.enumerated() where targets.contains(key(m.0)) && key(m.0) != key(m.1) {
            let tmp = m.0.deletingLastPathComponent()
                .appendingPathComponent(".widerename-\(UUID().uuidString).\(m.0.pathExtension)")
            do { try fm.moveItem(at: m.0, to: tmp); current[n] = tmp }
            catch { results[n] = error.localizedDescription }
        }
        // 2단계: 목표 이름으로
        for (n, m) in moves.enumerated() where results[n] == nil {
            if fm.fileExists(atPath: m.1.path) && key(current[n]) != key(m.1) {
                results[n] = "같은 이름의 파일이 이미 있어요"
            } else {
                do { try fm.moveItem(at: current[n], to: m.1); continue }
                catch { results[n] = error.localizedDescription }
            }
            if current[n] != m.0 { try? fm.moveItem(at: current[n], to: m.0) }   // 임시 이름이면 원래대로
        }
        return results
    }
}

// MARK: - 화면

struct ContentView: View {
    @State private var store = Store()
    @State private var selection = Set<UUID>()
    @State private var dropTargeted = false
    @State private var confirmRename = false
    @ObservedObject private var opened = OpenedFiles.shared

    var body: some View {
        VStack(spacing: 0) {
            options
            Divider()
            if store.items.isEmpty { placeholder } else { table }
            Divider()
            footer
        }
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            Task { await store.add(await Self.urls(from: providers)) }
            return true
        }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 10).stroke(Color.accentColor, lineWidth: 3).padding(4)
                    .allowsHitTesting(false)
            }
        }
        .onReceive(opened.$pending) { urls in
            guard !urls.isEmpty else { return }
            opened.pending = []
            Task { await store.add(urls) }
        }
        .confirmationDialog("\(store.readyCount)개 파일의 이름을 바꿀까요?", isPresented: $confirmRename) {
            Button("이름 변경") { store.renameAll() }
            Button("취소", role: .cancel) {}
        } message: {
            Text("바꾼 직후에는 '되돌리기'로 원래 이름으로 돌릴 수 있어요.")
        }
    }

    private var options: some View {
        HStack(spacing: 18) {
            Button { openPanel() } label: { Label("추가…", systemImage: "plus") }
                .keyboardShortcut("o")
            Toggle("하위 폴더 포함", isOn: $store.includeSubfolders)
            Toggle("밀리초 항상 붙이기", isOn: $store.includeMillis)
                .help("끄면 YYYYMMDD_HHMMSS. 같은 초에 찍힌 연사는 자동으로 _밀리초가 붙어요.")
            Toggle("메타데이터 없으면 파일 날짜 사용", isOn: $store.useFileDateFallback)
                .help("스크린샷·편집본처럼 촬영 시각이 없는 파일은 파일 생성일/수정일 중 이른 날짜를 씁니다.")
            Spacer()
            Button("목록 비우기") { store.clear(); selection.removeAll() }
                .disabled(store.items.isEmpty)
        }
        .toggleStyle(.checkbox)
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    private var placeholder: some View {
        VStack(spacing: 12) {
            Image(systemName: "photo.on.rectangle.angled").font(.system(size: 54)).foregroundStyle(.secondary)
            Text("사진·영상 파일이나 폴더를 여기에 끌어다 놓으세요").font(.title3)
            Text("촬영 시각(EXIF·영상 메타데이터)을 읽어 YYYYMMDD_HHMMSS 형식 이름을 만들어요")
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var table: some View {
        Table(store.items, selection: $selection) {
            TableColumn("") { item in
                Toggle("", isOn: Binding(get: { store.item(item.id)?.enabled ?? false },
                                         set: { store.setEnabled(item.id, $0) }))
                    .labelsHidden().toggleStyle(.checkbox)
            }.width(22)
            TableColumn("원래 이름") { item in
                Text(item.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
            }.width(min: 120, ideal: 200)
            TableColumn("새 이름") { item in
                Text(item.newName ?? "—").lineLimit(1)
                    .foregroundStyle(item.status == .ready ? Color.primary : Color.secondary)
                    .fontWeight(item.status == .ready ? .medium : .regular)
            }.width(min: 140, ideal: 220)
            TableColumn("촬영 시각") { item in
                Text((item.used ?? item.meta)?.display ?? "").monospacedDigit().foregroundStyle(.secondary)
            }.width(min: 150, ideal: 170)
            TableColumn("출처") { item in
                let src = (item.used ?? item.meta)?.source
                Text(src?.rawValue ?? "")
                    .foregroundStyle(src == .fileDate ? Color.orange : Color.secondary)
            }.width(min: 70, ideal: 100)
            TableColumn("상태") { item in statusView(item.status) }.width(min: 70, ideal: 90)
            TableColumn("폴더") { item in
                Text(item.dir.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                    .lineLimit(1).truncationMode(.head).foregroundStyle(.secondary)
            }.width(min: 100, ideal: 220)
        }
        .contextMenu(forSelectionType: UUID.self) { ids in
            Button("Finder에서 보기") {
                NSWorkspace.shared.activateFileViewerSelecting(ids.compactMap { store.item($0)?.url })
            }
            Button("목록에서 빼기") { store.remove(ids); selection.subtract(ids) }
        }
        .onDeleteCommand { store.remove(selection); selection.removeAll() }
    }

    @ViewBuilder private func statusView(_ s: ItemStatus) -> some View {
        switch s {
        case .loading: ProgressView().controlSize(.small)
        case .ready: Label("변경 예정", systemImage: "arrow.right.circle").foregroundStyle(.blue)
        case .unchanged: Label("그대로", systemImage: "equal.circle").foregroundStyle(.secondary)
        case .noDate: Label("날짜 없음", systemImage: "questionmark.circle").foregroundStyle(.orange)
        case .excluded: Label("제외", systemImage: "minus.circle").foregroundStyle(.secondary)
        case .done: Label("완료", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed(let e): Label("실패", systemImage: "xmark.octagon.fill").foregroundStyle(.red).help(e)
        }
    }

    private var footer: some View {
        HStack(spacing: 14) {
            if store.loadingCount > 0 {
                ProgressView().controlSize(.small)
                Text("메타데이터 읽는 중… \(store.loadingCount)개 남음")
            } else if !store.items.isEmpty {
                Text("총 \(store.items.count)개 · 변경 예정 \(store.readyCount)개"
                     + (store.noDateCount > 0 ? " · 날짜 없음 \(store.noDateCount)개" : ""))
            }
            if let m = store.message { Text(m).foregroundStyle(.secondary) }
            Spacer()
            Button("되돌리기") { store.undo() }
                .disabled(store.undoLog.isEmpty)
            Button("이름 변경 (\(store.readyCount))") { confirmRename = true }
                .keyboardShortcut(.return, modifiers: .command)
                .buttonStyle(.borderedProminent)
                .disabled(store.readyCount == 0 || store.loadingCount > 0)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    private func openPanel() {
        let p = NSOpenPanel()
        p.canChooseFiles = true
        p.canChooseDirectories = true
        p.allowsMultipleSelection = true
        p.prompt = "추가"
        if p.runModal() == .OK { Task { await store.add(p.urls) } }
    }

    static func urls(from providers: [NSItemProvider]) async -> [URL] {
        await withTaskGroup(of: URL?.self) { group in
            for p in providers {
                group.addTask {
                    await withCheckedContinuation { cont in
                        _ = p.loadObject(ofClass: URL.self) { url, _ in cont.resume(returning: url) }
                    }
                }
            }
            var out: [URL] = []
            for await u in group { if let u { out.append(u) } }
            return out
        }
    }
}

// MARK: - 앱

/// Dock 아이콘에 끌어다 놓거나 "다음으로 열기"로 들어온 파일
@MainActor final class OpenedFiles: ObservableObject {
    static let shared = OpenedFiles()
    @Published var pending: [URL] = []
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func application(_ application: NSApplication, open urls: [URL]) {
        Task { @MainActor in OpenedFiles.shared.pending += urls }
    }
}

struct WideRenameApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    var body: some Scene {
        WindowGroup("Wide Rename") {
            ContentView().frame(minWidth: 960, minHeight: 520)
        }
        .defaultSize(width: 1180, height: 700)
    }
}

@main
enum Main {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        // 터미널 확인용: WideRename --plan [--ms] [--apply] <파일/폴더…>
        if args.first == "--plan" {
            Task { @MainActor in
                await runCLI(Array(args.dropFirst()))
                exit(0)
            }
            dispatchMain()
        } else {
            WideRenameApp.main()
        }
    }

    @MainActor static func runCLI(_ args: [String]) async {
        let store = Store()
        store.includeMillis = args.contains("--ms")
        await store.add(args.filter { !$0.hasPrefix("--") }.map { URL(fileURLWithPath: $0) })
        for it in store.items {
            let c = it.used ?? it.meta
            print("\(it.url.lastPathComponent)\t→ \(it.newName ?? "-")\t[\(c?.source.rawValue ?? "-") \(c?.display ?? "")]\t\(it.status)")
        }
        if args.contains("--apply") {
            store.renameAll()
            print(store.message ?? "")
            if args.contains("--undo") {
                store.undo()
                print(store.message ?? "")
            }
        }
    }
}
