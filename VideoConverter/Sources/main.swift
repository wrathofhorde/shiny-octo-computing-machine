import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - 설정

let videoExtensions: Set<String> = [
    "mp4", "mov", "m4v", "mkv", "avi", "wmv", "flv", "webm",
    "mts", "m2ts", "ts", "3gp", "mpg", "mpeg",
]
/// 이 확장자는 그대로 유지하고, 나머지는 mp4로 저장
let keepExtensions: Set<String> = ["mp4", "mov", "m4v", "mkv"]
let targetShortSide = 720
/// 하드웨어 인코더 화질 값(1~100). 올리면 화질↑ 크기↑
/// 실제 2시간 영상 측정(HEVC 하드웨어): 55 → VMAF 85/647MB, 60 → 88/771MB, 65 → 90/945MB, 70 → 93/1352MB
let hwQuality = 60

enum Codec: String, CaseIterable, Identifiable {
    case hevchw = "HEVC 하드웨어 (빠르고 작음)"
    case h264hw = "H.264 하드웨어 (빠름)"
    case hevc = "HEVC (가장 작은 크기)"
    case h264 = "H.264 (호환성 좋음)"
    var id: String { rawValue }
}

/// 해상도: 짧은 변을 720으로 줄이거나, 원본 크기 그대로 두기
enum Resize: String, CaseIterable, Identifiable {
    case p720 = "720p로 줄이기"
    case keep = "원본 해상도 유지"
    var id: String { rawValue }
}

/// 화질 개선: 오래되거나 노이즈가 많은 영상용 필터 (해상도는 바꾸지 않음)
/// 인터레이스(가로 줄무늬) 프레임은 개선을 켜면 자동으로 디인터레이스한다
enum Enhance: String, CaseIterable, Identifiable {
    case off = "화질 개선 끄기"
    case light = "화질 개선: 약하게"
    case medium = "화질 개선: 보통"
    case strong = "화질 개선: 강하게"
    var id: String { rawValue }
    /// 크기 조절 뒤에 거는 필터: 노이즈 제거 → 밴딩(줄무늬) 완화 → 약한 샤프닝
    var filter: String? {
        switch self {
        case .off: return nil
        case .light: return "hqdn3d=2:1.5:3:2.5"
        case .medium: return "hqdn3d=4:3:6:4.5,gradfun=1.2:16,cas=0.2"
        case .strong: return "hqdn3d=6:4.5:9:7,gradfun=1.5:16,cas=0.3"
        }
    }
}

let cpuCores = max(1, ProcessInfo.processInfo.activeProcessorCount)

/// CPU 사용 제한: ffmpeg가 쓰는 스레드 수를 코어 수의 비율로 제한
enum CPULimit: Int, CaseIterable, Identifiable {
    case full = 100, p75 = 75, p50 = 50, p25 = 25
    var id: Int { rawValue }
    var threads: Int? {
        self == .full ? nil : max(1, Int((Double(cpuCores) * Double(rawValue) / 100).rounded()))
    }
    var label: String {
        self == .full ? "CPU 최대" : "CPU \(rawValue)% (\(threads!)코어)"
    }
}

func findTool(_ name: String) -> String? {
    let candidates = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/opt/local/bin"]
    for dir in candidates {
        let path = "\(dir)/\(name)"
        if FileManager.default.isExecutableFile(atPath: path) { return path }
    }
    return nil
}

func formatBytes(_ n: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
}

func formatDuration(_ s: Double) -> String {
    let t = Int(s.rounded())
    let h = t / 3600, m = (t % 3600) / 60, sec = t % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%02d:%02d", m, sec)
}

// MARK: - 모델

enum ItemStatus: Equatable {
    case waiting, converting, done, cancelled
    case failed(String)

    var isPending: Bool {
        switch self {
        case .waiting, .cancelled, .failed: return true
        default: return false
        }
    }
}

struct ProbeInfo {
    var width = 0
    var height = 0
    var duration: Double = 0
    var bitRate: Int = 0
}

struct VideoItem: Identifiable {
    let id = UUID()
    let url: URL
    var inputSize: Int64
    var info: ProbeInfo?
    var progress: Double = 0
    var status: ItemStatus = .waiting
    var outputURL: URL?
    var outputSize: Int64?
    var startedAt: Date?
    var elapsed: Double = 0   // 변환에 걸린 시간(초)

    func targetSize(_ resize: Resize) -> (Int, Int)? {
        guard let i = info, i.width > 0, i.height > 0 else { return nil }
        if resize == .keep { return (i.width, i.height) }
        func even(_ v: Double) -> Int { max(2, Int((v / 2).rounded()) * 2) }
        if i.width >= i.height {
            let h = min(targetShortSide, i.height)
            return (even(Double(i.width) * Double(h) / Double(i.height)), h - h % 2)
        } else {
            let w = min(targetShortSide, i.width)
            return (w - w % 2, even(Double(i.height) * Double(w) / Double(i.width)))
        }
    }
}

final class ErrorBuffer: @unchecked Sendable {
    private var data = Data()
    private let lock = NSLock()
    func append(_ d: Data) { lock.lock(); data.append(d); lock.unlock() }
    var string: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
}

@MainActor
final class ConverterModel: ObservableObject {
    @Published var items: [VideoItem] = [] { didSet { updateDockBadge() } }
    @Published var isConverting = false { didSet { updateDockBadge() } }
    @Published var codec: Codec = Codec(rawValue: UserDefaults.standard.string(forKey: "codec2") ?? "") ?? .hevchw {
        didSet { UserDefaults.standard.set(codec.rawValue, forKey: "codec2") }
    }
    @Published var cpuLimit: CPULimit = CPULimit(rawValue: UserDefaults.standard.integer(forKey: "cpuLimit")) ?? .full {
        didSet { UserDefaults.standard.set(cpuLimit.rawValue, forKey: "cpuLimit") }
    }
    @Published var resize: Resize = Resize(rawValue: UserDefaults.standard.string(forKey: "resize") ?? "") ?? .p720 {
        didSet { UserDefaults.standard.set(resize.rawValue, forKey: "resize") }
    }
    @Published var enhance: Enhance = Enhance(rawValue: UserDefaults.standard.string(forKey: "enhance") ?? "") ?? .off {
        didSet { UserDefaults.standard.set(enhance.rawValue, forKey: "enhance") }
    }

    let ffmpegPath = findTool("ffmpeg")
    let ffprobePath = findTool("ffprobe")

    /// 이번 변환 전체에 걸린 시간(초). 변환을 시작할 때마다 0부터 다시 잰다
    @Published var totalElapsed: Double = 0
    private var batchStart: Date?
    private var clock: Timer?

    private func tick() {
        let now = Date()
        if let b = batchStart { totalElapsed = now.timeIntervalSince(b) }
        if let i = items.firstIndex(where: { $0.status == .converting }), let s = items[i].startedAt {
            items[i].elapsed = now.timeIntervalSince(s)
        }
    }

    private var cancelRequested = false
    private var currentProcess: Process?
    private var activity: NSObjectProtocol?

    // MARK: Dock 배지 (변환 중: 전체 진행률 %, 끝나면 앱을 열어볼 때까지 ✓)

    private var finishedBadge = false
    private var lastBadge: String?
    private var activeObserver: NSObjectProtocol?

    /// 앱 종료 처리(AppDelegate)에서 접근하기 위한 참조
    static weak var current: ConverterModel?

    init() {
        ConverterModel.current = self
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.finishedBadge else { return }
                self.finishedBadge = false
                self.updateDockBadge()
            }
        }
    }

    private func updateDockBadge() {
        let label: String?
        if isConverting {
            label = "\(Int(overallProgress * 100))%"
        } else {
            label = finishedBadge ? "✓" : nil
        }
        guard label != lastBadge else { return }
        lastBadge = label
        NSApp?.dockTile.badgeLabel = label
    }

    // 전체 진행률 (영상 길이 기준 가중치)
    var overallProgress: Double {
        let active = items.filter { $0.status != .cancelled || isConverting }
        guard !active.isEmpty else { return 0 }
        var total = 0.0, done = 0.0
        for it in active {
            let w = max(it.info?.duration ?? 1, 1)
            total += w
            done += w * (it.status == .done ? 1 : it.progress)
        }
        return total > 0 ? done / total : 0
    }
    var doneCount: Int { items.filter { $0.status == .done }.count }
    var pendingCount: Int { items.filter { $0.status.isPending }.count }

    // MARK: 파일 추가

    func handleDrop(_ providers: [NSItemProvider]) {
        for p in providers {
            _ = p.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in self.add(urls: [url]) }
            }
        }
    }

    func openPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.allowedContentTypes = [.movie, .video, .folder]
        if panel.runModal() == .OK { add(urls: panel.urls) }
    }

    func add(urls: [URL]) {
        var files: [URL] = []
        for url in urls {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                let en = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil,
                                                        options: [.skipsHiddenFiles])
                while let f = en?.nextObject() as? URL {
                    if videoExtensions.contains(f.pathExtension.lowercased()) { files.append(f) }
                }
            } else if videoExtensions.contains(url.pathExtension.lowercased()) {
                files.append(url)
            }
        }
        for f in files.sorted(by: { $0.path.localizedStandardCompare($1.path) == .orderedAscending }) {
            if items.contains(where: { $0.url.standardizedFileURL == f.standardizedFileURL }) { continue }
            let size = (try? FileManager.default.attributesOfItem(atPath: f.path)[.size] as? Int64) ?? 0
            let item = VideoItem(url: f, inputSize: size)
            items.append(item)
            let id = item.id
            let probe = ffprobePath
            Task.detached {
                let info = ConverterModel.probe(f, ffprobe: probe)
                await MainActor.run {
                    if let i = self.items.firstIndex(where: { $0.id == id }) { self.items[i].info = info }
                }
            }
        }
    }

    func remove(_ id: UUID) {
        items.removeAll { $0.id == id && $0.status != .converting }
    }

    func clearAll() {
        items.removeAll { $0.status != .converting }
    }

    func clearDone() {
        items.removeAll { $0.status == .done }
    }

    // MARK: ffprobe

    nonisolated static func probe(_ url: URL, ffprobe: String?) -> ProbeInfo? {
        guard let ffprobe else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffprobe)
        p.arguments = ["-v", "error", "-select_streams", "v:0",
                       "-show_entries", "stream=width,height:stream_side_data=rotation:format=duration,bit_rate",
                       "-of", "json", url.path]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var info = ProbeInfo()
        if let s = (json["streams"] as? [[String: Any]])?.first {
            info.width = s["width"] as? Int ?? 0
            info.height = s["height"] as? Int ?? 0
            if let sides = s["side_data_list"] as? [[String: Any]] {
                for sd in sides {
                    if let r = sd["rotation"] as? Int ?? (sd["rotation"] as? Double).map({ Int($0) }),
                       abs(r) % 180 == 90 {
                        swap(&info.width, &info.height)
                    }
                }
            }
        }
        if let f = json["format"] as? [String: Any] {
            info.duration = Double(f["duration"] as? String ?? "") ?? 0
            info.bitRate = Int(f["bit_rate"] as? String ?? "") ?? 0
        }
        return info
    }

    // MARK: 변환

    func startAll() {
        guard !isConverting, ffmpegPath != nil else { return }
        isConverting = true
        cancelRequested = false
        batchStart = Date()
        totalElapsed = 0
        clock = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled], reason: "동영상 변환 중")
        for i in items.indices where items[i].status.isPending {
            items[i].status = .waiting
            items[i].progress = 0
        }
        Task {
            while !cancelRequested, let next = items.first(where: { $0.status == .waiting }) {
                await convert(next.id)
            }
            clock?.invalidate(); clock = nil
            tick()
            batchStart = nil
            if let a = activity { ProcessInfo.processInfo.endActivity(a); activity = nil }
            finishedBadge = !cancelRequested && !NSApp.isActive
            isConverting = false
            if !cancelRequested { NSApp.requestUserAttention(.informationalRequest) }
        }
    }

    func cancel() {
        cancelRequested = true
        currentProcess?.terminate()
    }

    /// 앱을 종료할 때: ffmpeg가 혼자 남아 계속 돌지 않도록 끝내고, 만들던 파일을 지운다
    func stopForQuit() {
        cancelRequested = true
        guard let p = currentProcess, p.isRunning else { return }
        let out = items.first { $0.status == .converting }?.outputURL
        p.terminate()
        let deadline = Date().addingTimeInterval(3)
        while p.isRunning && Date() < deadline { usleep(50_000) }
        if p.isRunning { kill(p.processIdentifier, SIGKILL); p.waitUntilExit() }
        if let out { try? FileManager.default.removeItem(at: out) }
    }

    private func index(_ id: UUID) -> Int? { items.firstIndex { $0.id == id } }

    private func outputURL(for src: URL) -> URL {
        let dir = src.deletingLastPathComponent()
        let base = src.deletingPathExtension().lastPathComponent
        let ext0 = src.pathExtension.lowercased()
        let ext = keepExtensions.contains(ext0) ? src.pathExtension : "mp4"
        var n = 1
        while true {
            let u = dir.appendingPathComponent("\(base)(\(n)).\(ext)")
            if !FileManager.default.fileExists(atPath: u.path) { return u }
            n += 1
        }
    }

    private func buildArgs(_ item: VideoItem, out: URL) -> [String] {
        let s = targetShortSide
        // 가로/세로 영상 모두 짧은 변을 720으로 (원본이 더 작으면 그대로)
        var filters: [String] = []
        // 디인터레이스는 크기를 바꾸기 전에 (인터레이스로 표시된 프레임만 처리)
        if enhance != .off { filters.append("bwdif=deint=interlaced") }
        if resize == .p720 {
            filters.append("scale='if(gte(iw,ih),-2,trunc(min(\(s),iw)/2)*2)':'if(gte(iw,ih),trunc(min(\(s),ih)/2)*2,-2)'")
        }
        if let f = enhance.filter { filters.append(f) }
        let n = cpuLimit.threads
        var a = ["-hide_banner", "-nostdin", "-y", "-v", "error"]
        if let n { a += ["-threads", "\(n)", "-filter_threads", "\(n)"] }  // 디코더/필터 스레드
        // 원본 읽기(디코딩)도 전용 칩으로. 지원하지 않는 형식이면 ffmpeg가 자동으로 CPU 디코딩으로 넘어감
        a += ["-hwaccel", "videotoolbox",
              "-i", item.url.path,
              "-map", "0:v:0", "-map", "0:a:0?",
              "-map_metadata", "0"]
        if !filters.isEmpty { a += ["-vf", filters.joined(separator: ",")] }
        switch codec {
        case .h264:
            a += ["-c:v", "libx264", "-preset", "medium", "-crf", "23", "-pix_fmt", "yuv420p"]
            if let n { a += ["-threads", "\(n)"] }
        case .hevc:
            var x265 = "log-level=error"
            if let n { x265 += ":pools=\(n):frame-threads=\(max(1, min(4, n / 2)))" }
            a += ["-c:v", "libx265", "-preset", "medium", "-crf", "26", "-pix_fmt", "yuv420p",
                  "-tag:v", "hvc1", "-x265-params", x265]
        case .hevchw:
            // 화질 고정(-q:v, 1~100 높을수록 고화질). 크기는 영상 내용에 따라 달라짐
            a += ["-c:v", "hevc_videotoolbox", "-q:v", "\(hwQuality)", "-pix_fmt", "yuv420p", "-tag:v", "hvc1"]
        case .h264hw:
            a += ["-c:v", "h264_videotoolbox", "-q:v", "\(hwQuality)", "-pix_fmt", "yuv420p"]
        }
        a += ["-c:a", "aac", "-b:a", "128k"]
        if ["mp4", "mov", "m4v"].contains(out.pathExtension.lowercased()) {
            a += ["-movflags", "+faststart"]
        }
        a += ["-progress", "pipe:1", "-nostats", out.path]
        return a
    }

    private func convert(_ id: UUID) async {
        guard let idx = index(id) else { return }
        if items[idx].info == nil {
            let url = items[idx].url, probe = ffprobePath
            let info = await Task.detached { ConverterModel.probe(url, ffprobe: probe) }.value
            if let i = index(id) { items[i].info = info }
        }
        guard let i0 = index(id) else { return }
        let out = outputURL(for: items[i0].url)
        items[i0].status = .converting
        items[i0].progress = 0
        items[i0].startedAt = Date()
        items[i0].elapsed = 0
        items[i0].outputURL = out
        let args = buildArgs(items[i0], out: out)
        let duration = items[i0].info?.duration ?? 0

        let (code, err) = await run(args, duration: duration, id: id)
        currentProcess = nil

        guard let i = index(id) else { return }
        items[i].elapsed = Date().timeIntervalSince(items[i].startedAt ?? Date())
        if cancelRequested {
            try? FileManager.default.removeItem(at: out)
            items[i].status = .cancelled
            items[i].progress = 0
            items[i].outputURL = nil
        } else if code == 0 {
            items[i].status = .done
            items[i].progress = 1
            items[i].outputSize = (try? FileManager.default.attributesOfItem(atPath: out.path)[.size] as? Int64) ?? nil
        } else {
            try? FileManager.default.removeItem(at: out)
            let msg = err.split(separator: "\n").last.map(String.init) ?? "알 수 없는 오류 (코드 \(code))"
            items[i].status = .failed(msg)
            items[i].progress = 0
            items[i].outputURL = nil
        }
    }

    private func run(_ args: [String], duration: Double, id: UUID) async -> (Int32, String) {
        guard let ffmpeg = ffmpegPath else { return (-1, "ffmpeg를 찾을 수 없습니다") }
        return await withCheckedContinuation { cont in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: ffmpeg)
            p.arguments = args
            p.standardInput = FileHandle.nullDevice
            let outPipe = Pipe(), errPipe = Pipe()
            p.standardOutput = outPipe
            p.standardError = errPipe
            let errBuf = ErrorBuffer()
            var lineBuf = ""
            outPipe.fileHandleForReading.readabilityHandler = { h in
                let d = h.availableData
                if d.isEmpty { return }
                lineBuf += String(decoding: d, as: UTF8.self)
                var latest: Double?
                while let r = lineBuf.range(of: "\n") {
                    let line = lineBuf[..<r.lowerBound]
                    if line.hasPrefix("out_time_us="), let v = Double(line.dropFirst(12)), duration > 0 {
                        latest = min(1, max(0, v / 1_000_000 / duration))
                    }
                    lineBuf.removeSubrange(..<r.upperBound)
                }
                if let prog = latest {
                    Task { @MainActor in
                        if let i = self.items.firstIndex(where: { $0.id == id }),
                           self.items[i].status == .converting, prog > self.items[i].progress {
                            self.items[i].progress = prog
                        }
                    }
                }
            }
            errPipe.fileHandleForReading.readabilityHandler = { h in
                let d = h.availableData
                if !d.isEmpty { errBuf.append(d) }
            }
            p.terminationHandler = { proc in
                outPipe.fileHandleForReading.readabilityHandler = nil
                errPipe.fileHandleForReading.readabilityHandler = nil
                errBuf.append(errPipe.fileHandleForReading.readDataToEndOfFile())
                cont.resume(returning: (proc.terminationStatus, errBuf.string))
            }
            do {
                try p.run()
                self.currentProcess = p
            } catch {
                cont.resume(returning: (-1, error.localizedDescription))
            }
        }
    }
}

// MARK: - UI

struct ItemRow: View {
    let item: VideoItem
    let resize: Resize
    let canRemove: Bool
    let onRemove: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            statusIcon.frame(width: 22)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(item.url.lastPathComponent)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(rightLabel)
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                ProgressView(value: item.status == .done ? 1 : item.progress)
                    .progressViewStyle(.linear)
                    .tint(tint)
            }
            if item.status == .done, let out = item.outputURL {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([out])
                } label: { Image(systemName: "magnifyingglass") }
                    .buttonStyle(.borderless)
                    .help("Finder에서 보기")
            }
            Button(action: onRemove) { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .disabled(!canRemove)
                .help("목록에서 제거")
        }
        .padding(.vertical, 6)
    }

    private var tint: Color {
        switch item.status {
        case .done: return .green
        case .failed: return .red
        default: return .accentColor
        }
    }

    @ViewBuilder private var statusIcon: some View {
        switch item.status {
        case .waiting: Image(systemName: "film").foregroundStyle(.secondary)
        case .converting: ProgressView().controlSize(.small)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .cancelled: Image(systemName: "stop.circle").foregroundStyle(.orange)
        case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
        }
    }

    private var rightLabel: String {
        switch item.status {
        case .waiting: return "대기"
        case .converting: return "\(Int(item.progress * 100))% · \(formatDuration(item.elapsed))"
        case .done:
            let time = "\(formatDuration(item.elapsed)) 소요"
            if let o = item.outputSize, item.inputSize > 0 {
                let pct = Int((1 - Double(o) / Double(item.inputSize)) * 100)
                return "\(formatBytes(item.inputSize)) → \(formatBytes(o)) (\(pct >= 0 ? "-" : "+")\(abs(pct))%) · \(time)"
            }
            return "완료 · \(time)"
        case .cancelled: return "취소됨"
        case .failed: return "실패"
        }
    }

    private var detail: String {
        if case .failed(let msg) = item.status { return msg }
        var parts: [String] = []
        if let i = item.info, i.width > 0 {
            var res = "\(i.width)×\(i.height)"
            if let t = item.targetSize(resize), t.0 != i.width || t.1 != i.height { res += " → \(t.0)×\(t.1)" }
            parts.append(res)
            if i.duration > 0 { parts.append(formatDuration(i.duration)) }
        } else {
            parts.append("정보 확인 중…")
        }
        parts.append(formatBytes(item.inputSize))
        if item.status == .done, let o = item.outputURL { parts.append("저장: \(o.lastPathComponent)") }
        return parts.joined(separator: " · ")
    }
}

struct ContentView: View {
    @EnvironmentObject var vm: ConverterModel
    @State private var isTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                if vm.items.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "square.and.arrow.down.on.square")
                            .font(.system(size: 48, weight: .light))
                            .foregroundStyle(.secondary)
                        Text("동영상 파일이나 폴더를 여기로 끌어다 놓으세요")
                            .font(.title3)
                        Text(vm.resize == .p720
                             ? "짧은 변 기준 720p로 줄여서 원본과 같은 폴더에 \"파일이름(1).확장자\"로 저장합니다"
                             : "원본 해상도 그대로 원본과 같은 폴더에 \"파일이름(1).확장자\"로 저장합니다")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Button("파일 선택…") { vm.openPanel() }
                            .padding(.top, 4)
                    }
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(vm.items) { item in
                            ItemRow(item: item, resize: vm.resize, canRemove: item.status != .converting) {
                                vm.remove(item.id)
                            }
                        }
                    }
                    .listStyle(.inset(alternatesRowBackgrounds: true))
                }
                if isTargeted {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8]))
                        .background(Color.accentColor.opacity(0.08))
                        .padding(8)
                        .allowsHitTesting(false)
                }
            }
            .onDrop(of: [.fileURL], isTargeted: $isTargeted) { providers in
                vm.handleDrop(providers)
                return true
            }

            Divider()
            bottomBar.padding(14)
        }
        .alert("ffmpeg를 찾을 수 없습니다", isPresented: .constant(vm.ffmpegPath == nil)) {
            Button("종료") { NSApp.terminate(nil) }
        } message: {
            Text("Homebrew로 설치해 주세요: brew install ffmpeg")
        }
    }

    private var bottomBar: some View {
        VStack(spacing: 10) {
            HStack {
                Text("전체 진행률")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Text(summary)
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            ProgressView(value: vm.overallProgress)
                .progressViewStyle(.linear)
            HStack(spacing: 10) {
                Picker("코덱", selection: $vm.codec) {
                    ForEach(Codec.allCases) { Text($0.rawValue).tag($0) }
                }
                .frame(width: 260)
                .disabled(vm.isConverting)

                Picker("", selection: $vm.cpuLimit) {
                    ForEach(CPULimit.allCases) { Text($0.label).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                .disabled(vm.isConverting)
                .help("ffmpeg가 사용하는 스레드 수를 제한합니다 (다음 변환부터 적용)")

                Picker("", selection: $vm.resize) {
                    ForEach(Resize.allCases) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                .disabled(vm.isConverting)

                Picker("", selection: $vm.enhance) {
                    ForEach(Enhance.allCases) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                .disabled(vm.isConverting)
                .help("오래되거나 노이즈가 많은 영상용: 노이즈·줄무늬를 줄이고 살짝 선명하게 합니다. 인터레이스 영상은 자동으로 디인터레이스합니다")

                Spacer()
            }
            HStack(spacing: 10) {
                Spacer()

                Button("파일 추가…") { vm.openPanel() }
                Menu("정리") {
                    Button("완료된 항목 지우기") { vm.clearDone() }
                    Button("모두 지우기") { vm.clearAll() }
                }
                .fixedSize()
                .disabled(vm.items.isEmpty)

                if vm.isConverting {
                    Button(role: .cancel) { vm.cancel() } label: {
                        Label("중지", systemImage: "stop.fill").frame(minWidth: 70)
                    }
                    .controlSize(.large)
                } else {
                    Button { vm.startAll() } label: {
                        Label("변환", systemImage: "play.fill").frame(minWidth: 70)
                    }
                    .controlSize(.large)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(vm.pendingCount == 0 || vm.ffmpegPath == nil)
                }
            }
        }
    }

    private var summary: String {
        let total = vm.items.count
        guard total > 0 else { return "파일 없음" }
        var s = "\(vm.doneCount)/\(total) 완료 · \(Int(vm.overallProgress * 100))%"
        let done = vm.items.filter { $0.status == .done }
        let inSum = done.reduce(Int64(0)) { $0 + $1.inputSize }
        let outSum = done.reduce(Int64(0)) { $0 + ($1.outputSize ?? 0) }
        if inSum > outSum, outSum > 0 { s += " · \(formatBytes(inSum - outSum)) 절약" }
        if vm.totalElapsed >= 1 {
            s += vm.isConverting ? " · \(formatDuration(vm.totalElapsed)) 경과" : " · 총 \(formatDuration(vm.totalElapsed)) 소요"
        }
        return s
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// 변환 중에 종료하려 하면 확인을 받고, 종료할 때는 ffmpeg도 함께 끝낸다
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model = ConverterModel.current, model.isConverting else { return .terminateNow }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "변환 중입니다. 종료할까요?"
        alert.informativeText = "진행 중인 변환은 중단되고, 만들던 파일은 삭제됩니다. 이미 끝난 파일은 그대로 남습니다."
        alert.addButton(withTitle: "계속 변환")
        alert.addButton(withTitle: "종료")
        if alert.runModal() == .alertSecondButtonReturn {
            model.stopForQuit()
            return .terminateNow
        }
        return .terminateCancel
    }
}

@main
struct VideoConverterApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var vm = ConverterModel()

    var body: some Scene {
        WindowGroup("동영상 변환기") {
            ContentView()
                .environmentObject(vm)
                .frame(minWidth: 840, minHeight: 440)
        }
        .windowResizability(.contentMinSize)
    }
}
