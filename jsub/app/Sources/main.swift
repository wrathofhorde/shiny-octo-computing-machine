import SwiftUI
import AppKit
import UniformTypeIdentifiers
import AVFoundation

// MARK: - 설정

let mediaExtensions: Set<String> = [
    "mp4", "mov", "m4v", "mkv", "avi", "wmv", "flv", "webm", "mts", "m2ts", "ts", "3gp", "mpg", "mpeg",
    "mp3", "wav", "m4a", "aac", "flac", "ogg", "opus",
]

/// 앱에 내장된 엔진 (독립 파이썬 + jsub 스크립트)
let engineDir = Bundle.main.resourceURL!.appendingPathComponent("engine")
let pythonURL = engineDir.appendingPathComponent("python/bin/python3")
let scriptURL = engineDir.appendingPathComponent("jsub/jsub.py")

/// 모델은 앱 밖, 사용자 폴더에 둠 (앱을 다시 설치해도 유지)
let modelsDir = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/자막 생성기/models")
let asrModel = "whisper-large-v3-turbo"
/// 문서 분석·원문 교정용 (번역에도 씀, 번역 전용 모델이 없을 때)
let mtModel = "Qwen3.5-9B-4bit"
/// 번역 전용 (있으면 번역은 이 모델로)
let translateModel = "Index-Translate-9B-4bit"

func modelExists(_ name: String) -> Bool {
    FileManager.default.fileExists(atPath: modelsDir.appendingPathComponent(name).appendingPathComponent("config.json").path)
}

func formatDuration(_ s: Double) -> String {
    let t = Int(s.rounded())
    let h = t / 3600, m = (t % 3600) / 60, sec = t % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%02d:%02d", m, sec)
}

enum SpeechLang: String, CaseIterable, Identifiable {
    case ja, en, zh, ko
    var id: String { rawValue }
    var label: String {
        switch self {
        case .ja: return "일본어"
        case .en: return "영어"
        case .zh: return "중국어"
        case .ko: return "한국어"
        }
    }
}

enum OutFormat: String, CaseIterable, Identifiable {
    case srt = "srt", srtVtt = "srt,vtt"
    var id: String { rawValue }
    var label: String { self == .srt ? "SRT" : "SRT + VTT" }
}

let langNames = ["ja": "일본어", "en": "영어", "ko": "한국어", "zh": "중국어"]

// MARK: - 모델

enum ItemStatus: Equatable {
    case waiting, running, done, cancelled
    case failed(String)
    var isPending: Bool {
        switch self {
        case .waiting, .cancelled, .failed: return true
        default: return false
        }
    }
}

struct SubItem: Identifiable {
    let id = UUID()
    let url: URL
    var duration: Double = 0
    var status: ItemStatus = .waiting
    var progress: Double = 0
    var stage = ""
    var outputs: [URL] = []
    var outputLangs: [String] = []
    var startedAt: Date?
    var elapsed: Double = 0
    var analyzed = false   // 문서 분석을 지나면 다음 "asr"은 2차 인식
    var stageKey = ""                         // 시간 측정 중인 단계
    var stageStart: Date?
    var stageTimes: [(String, Double)] = []   // 단계별 소요 시간 (순서대로)

    mutating func enterStage(_ key: String, at now: Date = Date()) {
        if key == stageKey { return }
        closeStage(at: now)
        stageKey = key
        stageStart = now
    }

    mutating func closeStage(at now: Date = Date()) {
        guard !stageKey.isEmpty, let t0 = stageStart else { return }
        let dt = now.timeIntervalSince(t0)
        if let k = stageTimes.firstIndex(where: { $0.0 == stageKey }) { stageTimes[k].1 += dt }
        else { stageTimes.append((stageKey, dt)) }
        stageKey = ""
        stageStart = nil
    }
}

final class TextBuffer: @unchecked Sendable {
    private var data = Data()
    private let lock = NSLock()
    func append(_ d: Data) { lock.lock(); data.append(d); lock.unlock() }
    var string: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
}

@MainActor
final class SubtitleModel: ObservableObject {
    static let shared = SubtitleModel()

    @Published var items: [SubItem] = [] { didSet { updateDockBadge() } }
    @Published var isRunning = false { didSet { updateDockBadge() } }

    @Published var speechLang = SpeechLang(rawValue: UserDefaults.standard.string(forKey: "speechLang") ?? "") ?? .ja {
        didSet { UserDefaults.standard.set(speechLang.rawValue, forKey: "speechLang") }
    }
    @Published var toEnglish = UserDefaults.standard.object(forKey: "toEnglish") as? Bool ?? true {
        didSet { UserDefaults.standard.set(toEnglish, forKey: "toEnglish") }
    }
    @Published var toKorean = UserDefaults.standard.object(forKey: "toKorean") as? Bool ?? true {
        didSet { UserDefaults.standard.set(toKorean, forKey: "toKorean") }
    }
    @Published var format = OutFormat(rawValue: UserDefaults.standard.string(forKey: "format") ?? "") ?? .srt {
        didSet { UserDefaults.standard.set(format.rawValue, forKey: "format") }
    }
    @Published var speakers = UserDefaults.standard.object(forKey: "speakers") as? Bool ?? true {
        didSet { UserDefaults.standard.set(speakers, forKey: "speakers") }
    }
    /// 정밀 모드: 번역 모델로 문서 분석 → 이름·용어 힌트로 2차 인식 → 같은 소리 오류 교정 → 번역 검수
    @Published var precise = UserDefaults.standard.object(forKey: "precise") as? Bool ?? true {
        didSet { UserDefaults.standard.set(precise, forKey: "precise") }
    }
    /// CPU 사용 상한 (전체 코어 대비 %)
    @Published var cpuLimit = UserDefaults.standard.object(forKey: "cpuLimit") as? Int ?? 50 {
        didSet { UserDefaults.standard.set(cpuLimit, forKey: "cpuLimit") }
    }
    @Published var autoStart = UserDefaults.standard.object(forKey: "autoStart") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoStart, forKey: "autoStart") }
    }

    var setupError: String? {
        if !FileManager.default.fileExists(atPath: scriptURL.path)
            || !FileManager.default.isExecutableFile(atPath: pythonURL.path) {
            return "앱 안의 자막 엔진이 손상되었습니다. 앱을 다시 설치해 주세요."
        }
        if !modelExists(asrModel) {
            return "음성 인식 모델(\(asrModel))이 없습니다.\n아래 폴더에 모델을 넣어 주세요:\n\(modelsDir.path)"
        }
        return nil
    }
    /// 번역 모델이 없으면 번역 옵션을 끔
    var hasMTModel: Bool { modelExists(mtModel) || modelExists(translateModel) }
    /// 화자 구분 모델이 없으면 대화 구분 옵션을 끔
    var hasDiarModel: Bool {
        let d = modelsDir.appendingPathComponent("diarization")
        return ["segmentation.onnx", "embedding.onnx"].allSatisfy {
            FileManager.default.fileExists(atPath: d.appendingPathComponent($0).path)
        }
    }

    private var cancelRequested = false
    private var currentProcess: Process?
    private var activity: NSObjectProtocol?
    private var finishedBadge = false
    private var lastBadge: String?
    private var activeObserver: NSObjectProtocol?

    init() {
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

    /// 번역할 언어 (음성 언어와 같은 언어는 제외)
    var targetLangs: [String] {
        guard hasMTModel else { return [] }
        var t: [String] = []
        if toEnglish { t.append("en") }
        if toKorean { t.append("ko") }
        return t.filter { $0 != speechLang.rawValue }
    }

    private func updateDockBadge() {
        let label: String? = isRunning ? "\(Int(overallProgress * 100))%" : (finishedBadge ? "✓" : nil)
        guard label != lastBadge else { return }
        lastBadge = label
        NSApp?.dockTile.badgeLabel = label
    }

    var overallProgress: Double {
        let active = items.filter { $0.status != .cancelled || isRunning }
        guard !active.isEmpty else { return 0 }
        var total = 0.0, done = 0.0
        for it in active {
            let w = max(it.duration, 1)
            total += w
            done += w * (it.status == .done ? 1 : it.progress)
        }
        return total > 0 ? done / total : 0
    }
    var doneCount: Int { items.filter { $0.status == .done }.count }
    var pendingCount: Int { items.filter { $0.status.isPending }.count }

    // MARK: 파일 추가

    func handleDrop(_ providers: [NSItemProvider]) {
        let group = DispatchGroup()
        let buf = URLBuffer()
        for p in providers {
            group.enter()
            _ = p.loadObject(ofClass: URL.self) { url, _ in
                if let url { buf.append(url) }
                group.leave()
            }
        }
        group.notify(queue: .main) { Task { @MainActor in self.add(urls: buf.urls) } }
    }

    func openPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.allowedContentTypes = [.movie, .video, .audio, .folder]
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
                    if mediaExtensions.contains(f.pathExtension.lowercased()) { files.append(f) }
                }
            } else if mediaExtensions.contains(url.pathExtension.lowercased()) {
                files.append(url)
            }
        }
        var added = false
        for f in files.sorted(by: { $0.path.localizedStandardCompare($1.path) == .orderedAscending }) {
            if items.contains(where: { $0.url.standardizedFileURL == f.standardizedFileURL && $0.status != .done }) {
                continue
            }
            let item = SubItem(url: f)
            items.append(item)
            added = true
            let id = item.id
            Task {
                let d = await SubtitleModel.probeDuration(f)
                if d > 0, let i = self.items.firstIndex(where: { $0.id == id }), self.items[i].duration == 0 {
                    self.items[i].duration = d
                }
            }
        }
        if added && autoStart && setupError == nil { startAll() }
    }

    func remove(_ id: UUID) { items.removeAll { $0.id == id && $0.status != .running } }
    func clearAll() { items.removeAll { $0.status != .running } }
    func clearDone() { items.removeAll { $0.status == .done } }

    /// 영상 길이 (AVFoundation이 못 읽는 webm/mkv 등은 엔진이 알려줌)
    nonisolated static func probeDuration(_ url: URL) async -> Double {
        guard let d = try? await AVURLAsset(url: url).load(.duration), d.isNumeric else { return 0 }
        return d.seconds
    }

    // MARK: 실행

    func startAll() {
        guard !isRunning, setupError == nil else { return }
        isRunning = true
        cancelRequested = false
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled], reason: "자막 생성 중")
        for i in items.indices where items[i].status.isPending {
            items[i].status = .waiting
            items[i].progress = 0
            items[i].stage = ""
        }
        Task {
            while !cancelRequested, let next = items.first(where: { $0.status == .waiting }) {
                await process(next.id)
            }
            if let a = activity { ProcessInfo.processInfo.endActivity(a); activity = nil }
            finishedBadge = !cancelRequested && !NSApp.isActive
            isRunning = false
            if !cancelRequested { NSApp.requestUserAttention(.informationalRequest) }
        }
    }

    func cancel() {
        cancelRequested = true
        currentProcess?.terminate()
    }

    private func index(_ id: UUID) -> Int? { items.firstIndex { $0.id == id } }

    private func process(_ id: UUID) async {
        guard let i0 = index(id) else { return }
        let langs = targetLangs
        items[i0].status = .running
        items[i0].progress = 0
        items[i0].stage = "준비 중…"
        items[i0].outputs = []
        items[i0].outputLangs = []
        items[i0].startedAt = Date()
        items[i0].analyzed = false
        items[i0].stageKey = ""
        items[i0].stageStart = nil
        items[i0].stageTimes = []

        var args = [scriptURL.path, items[i0].url.path, "--lang", speechLang.rawValue,
                    "--format", format.rawValue, "--progress"]
        if !langs.isEmpty { args += ["--translate", langs.joined(separator: ",")] }
        if !(speakers && hasDiarModel) { args += ["--speakers", "-1"] }
        args += ["--cpu", String(cpuLimit)]
        let analyze = precise && hasMTModel
        if analyze && langs.isEmpty { args.append("--fix-source") }
        if !analyze { args += ["--no-analyze", "--no-review"] }
        stageAnalyze = analyze

        let (code, err) = await run(args, langs: langs, id: id)
        currentProcess = nil

        guard let i = index(id) else { return }
        items[i].elapsed = Date().timeIntervalSince(items[i].startedAt ?? Date())
        items[i].closeStage()
        if cancelRequested {
            items[i].status = .cancelled
            items[i].progress = 0
            items[i].stage = ""
        } else if code == 0 && !items[i].outputs.isEmpty {
            items[i].status = .done
            items[i].progress = 1
            items[i].stage = ""
        } else {
            let lines = err.split(separator: "\n").map(String.init)
                .filter { !$0.contains("Warning") && !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            let msg = items[i].stage.hasPrefix("오류:") ? String(items[i].stage.dropFirst(4))
                : (lines.last ?? "알 수 없는 오류 (코드 \(code))")
            items[i].status = .failed(msg.trimmingCharacters(in: .whitespaces))
            items[i].progress = 0
        }
    }

    /// 진행률 배분: 음성 인식 구간 + 번역 언어별 구간
    private var stageAnalyze = false

    /// 진행률 배분: (1차 인식 → [문서 분석 → 2차 인식 → 교정]) → 번역 언어별 구간
    private func overall(stage: String, p: Double, langs: [String], pass2: Bool) -> Double {
        // 긴 영상(1~2시간)에서 측정한 단계별 소요 시간에 맞춘 비율. 인식이 가장 오래 걸린다.
        let asrEnd = langs.isEmpty ? 1.0 : (stageAnalyze ? 0.55 : 0.45)
        if stageAnalyze {
            let s = asrEnd  // 원문 쪽 전체 구간을 비율로 나눔
            switch stage {
            case "extract": return 0.01
            case "asr": return pass2 ? s * (0.45 + 0.37 * p) : 0.02 + (s * 0.36 - 0.02) * p
            case "speakers": return s * (0.36 + 0.05 * p)
            case "load_mt": return s * 0.41
            case "analyze": return s * (0.41 + 0.04 * p)
            case "correct": return s * (0.82 + 0.18 * p)
            default: break
            }
        } else {
            switch stage {
            case "extract": return 0.01
            case "asr": return 0.02 + (asrEnd * 0.88 - 0.02) * p
            case "speakers": return asrEnd * 0.88 + asrEnd * 0.12 * p
            case "load_mt": return asrEnd
            default: break
            }
        }
        switch stage {
        default:
            if stage.hasPrefix("translate:"), let k = langs.firstIndex(of: String(stage.dropFirst(10))) {
                let share = (1 - asrEnd) / Double(langs.count)
                return asrEnd + share * (Double(k) + p)
            }
            return 0
        }
    }

    private func stageLabel(_ stage: String, pass2: Bool = false) -> String {
        switch stage {
        case "extract": return "음성 추출 중…"
        case "asr": return pass2 ? "이름·용어 반영해 다시 인식 중…" : "음성 인식 중…"
        case "analyze": return "내용 분석 중…"
        case "correct": return "인식 오류 교정 중…"
        case "speakers": return "화자 구분 중…"
        case "load_mt": return "번역 모델 불러오는 중…"
        default:
            if stage.hasPrefix("translate:") {
                return "\(langNames[String(stage.dropFirst(10))] ?? stage) 번역 중…"
            }
            return stage
        }
    }

    /// 완료 후 표시할 단계별 소요 시간의 이름 (모델 불러오기는 분석에 포함)
    private func timingName(_ stage: String, pass2: Bool) -> String {
        switch stage {
        case "extract": return "음성 추출"
        case "asr": return pass2 ? "2차 인식" : "음성 인식"
        case "speakers": return "화자 구분"
        case "load_mt", "analyze": return "내용 분석"
        case "correct": return "교정"
        default:
            if stage.hasPrefix("translate:") { return "\(langNames[String(stage.dropFirst(10))] ?? stage) 번역" }
            return stage
        }
    }

    private func handle(line: Substring, langs: [String], id: UUID) {
        guard line.hasPrefix("@@ "),
              let obj = try? JSONSerialization.jsonObject(with: Data(line.dropFirst(3).utf8)) as? [String: Any],
              let i = index(id) else { return }
        if let d = obj["duration"] as? Double, d > 0, items[i].duration == 0 { items[i].duration = d }
        if let stage = obj["stage"] as? String {
            let p = (obj["p"] as? Double) ?? Double(obj["p"] as? Int ?? 0)
            if stage == "analyze" { items[i].analyzed = true }
            items[i].enterStage(timingName(stage, pass2: items[i].analyzed))
            items[i].stage = stageLabel(stage, pass2: items[i].analyzed)
            let v = overall(stage: stage, p: p, langs: langs, pass2: items[i].analyzed)
            // 100%는 엔진이 끝났을 때만 (마지막 저장·정리 중에 100%로 멈춰 보이지 않게)
            let capped = min(v, 0.99)
            if capped > items[i].progress { items[i].progress = capped }
        }
        if let out = obj["out"] as? String {
            items[i].outputs.append(URL(fileURLWithPath: out))
            if let l = obj["lang"] as? String, !items[i].outputLangs.contains(l) { items[i].outputLangs.append(l) }
        }
        if let e = obj["error"] as? String { items[i].stage = "오류:" + e }
    }

    private func run(_ args: [String], langs: [String], id: UUID) async -> (Int32, String) {
        await withCheckedContinuation { cont in
            let p = Process()
            p.executableURL = pythonURL
            // -s: 사용자 site-packages 무시, -u: 즉시 출력
            p.arguments = ["-s", "-u"] + args
            p.currentDirectoryURL = engineDir
            // 낮은 우선순위: 다른 앱이 CPU를 쓰면 양보 (측정상 속도 차이 약 2%)
            p.qualityOfService = .utility
            var env = ProcessInfo.processInfo.environment
            for k in env.keys where k.hasPrefix("PYTHON") { env[k] = nil }
            env["HF_HUB_OFFLINE"] = "1"
            env["JSUB_MODELS"] = modelsDir.path
            // 컴파일된 .pyc는 앱 번들이 아니라 캐시 폴더에 저장
            env["PYTHONPYCACHEPREFIX"] = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Caches/자막 생성기/pycache").path
            p.environment = env
            p.standardInput = FileHandle.nullDevice
            let outPipe = Pipe(), errPipe = Pipe()
            p.standardOutput = outPipe
            p.standardError = errPipe
            let errBuf = TextBuffer()
            var pending = ""
            outPipe.fileHandleForReading.readabilityHandler = { h in
                let d = h.availableData
                if d.isEmpty { return }
                pending += String(decoding: d, as: UTF8.self)
                var lines: [Substring] = []
                while let r = pending.range(of: "\n") {
                    lines.append(Substring(pending[..<r.lowerBound]))
                    pending.removeSubrange(..<r.upperBound)
                }
                let copy = lines.map(String.init)
                if !copy.isEmpty {
                    Task { @MainActor in
                        for l in copy { self.handle(line: Substring(l), langs: langs, id: id) }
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
                // 마지막 줄들이 처리된 뒤에 결과를 돌려주도록 메인 큐를 한 번 거침
                Task { @MainActor in cont.resume(returning: (proc.terminationStatus, errBuf.string)) }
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

final class URLBuffer: @unchecked Sendable {
    private var list: [URL] = []
    private let lock = NSLock()
    func append(_ u: URL) { lock.lock(); list.append(u); lock.unlock() }
    var urls: [URL] { lock.lock(); defer { lock.unlock() }; return list }
}

// MARK: - UI

struct ItemRow: View {
    let item: SubItem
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
                if item.status == .done, !timing.isEmpty {
                    Text(timing)
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .textSelection(.enabled)
                }
                ProgressView(value: item.status == .done ? 1 : item.progress)
                    .progressViewStyle(.linear)
                    .tint(tint)
            }
            if !item.outputs.isEmpty {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting(item.outputs)
                } label: { Image(systemName: "magnifyingglass") }
                    .buttonStyle(.borderless)
                    .help("Finder에서 자막 파일 보기")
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
        case .running: ProgressView().controlSize(.small)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .cancelled: Image(systemName: "stop.circle").foregroundStyle(.orange)
        case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
        }
    }

    private var rightLabel: String {
        switch item.status {
        case .waiting: return "대기"
        case .running: return "\(Int(item.progress * 100))%"
        case .done:
            let ratio = item.duration > 0 ? String(format: " (영상의 %.2f배)", item.elapsed / item.duration) : ""
            return "완료 · \(formatDuration(item.elapsed)) 소요" + ratio
        case .cancelled: return "취소됨"
        case .failed: return "실패"
        }
    }

    /// 단계별 소요 시간: "음성 인식 27:48 · 화자 구분 04:48 · …" (1초 미만 단계는 생략)
    private var timing: String {
        item.stageTimes.filter { $0.1 >= 1 }
            .map { "\($0.0) \(formatDuration($0.1))" }
            .joined(separator: " · ")
    }

    private var detail: String {
        if case .failed(let msg) = item.status { return msg }
        var parts: [String] = []
        if item.duration > 0 { parts.append(formatDuration(item.duration)) }
        if item.status == .running, !item.stage.isEmpty { parts.append(item.stage) }
        if !item.outputLangs.isEmpty {
            parts.append("자막: " + item.outputLangs.map { langNames[$0] ?? $0 }.joined(separator: " · "))
        }
        return parts.isEmpty ? " " : parts.joined(separator: " · ")
    }
}

struct ContentView: View {
    @ObservedObject var vm = SubtitleModel.shared
    @State private var isTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                if vm.items.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "captions.bubble")
                            .font(.system(size: 48, weight: .light))
                            .foregroundStyle(.secondary)
                        Text("동영상 파일이나 폴더를 여기로 끌어다 놓으세요")
                            .font(.title3)
                        Text("원본과 같은 폴더에 \"파일이름.ja.srt\" 등 언어별 자막 파일로 저장합니다\n인터넷 연결 없이 이 Mac 안에서만 처리합니다")
                            .font(.callout)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.secondary)
                        Button("파일 선택…") { vm.openPanel() }
                            .padding(.top, 4)
                    }
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(vm.items) { item in
                            ItemRow(item: item, canRemove: item.status != .running) { vm.remove(item.id) }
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
        .alert("자막 생성기를 실행할 수 없습니다", isPresented: .constant(vm.setupError != nil)) {
            Button("종료") { NSApp.terminate(nil) }
        } message: {
            Text(vm.setupError ?? "")
        }
    }

    private var bottomBar: some View {
        VStack(spacing: 10) {
            HStack {
                Text("전체 진행률").font(.system(size: 12, weight: .semibold))
                Spacer()
                Text(summary)
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            ProgressView(value: vm.overallProgress).progressViewStyle(.linear)
            HStack(spacing: 14) {
                Picker("음성", selection: $vm.speechLang) {
                    ForEach(SpeechLang.allCases) { Text($0.label).tag($0) }
                }
                .fixedSize()
                .help("영상에서 말하는 언어")

                HStack(spacing: 8) {
                    Text("번역")
                    Toggle("영어", isOn: $vm.toEnglish)
                        .disabled(vm.speechLang == .en || !vm.hasMTModel)
                    Toggle("한국어", isOn: $vm.toKorean)
                        .disabled(vm.speechLang == .ko || !vm.hasMTModel)
                }
                .help(vm.hasMTModel ? "원어 자막과 함께 번역 자막 파일도 만듭니다 (로컬 번역 모델)"
                      : "번역 모델(\(mtModel))이 모델 폴더에 없어 번역을 사용할 수 없습니다")

                Toggle("대화 구분", isOn: $vm.speakers)
                    .disabled(!vm.hasDiarModel)
                    .help(vm.hasDiarModel
                          ? "목소리로 화자를 구분해 화자가 바뀌면 자막을 나누고, 짧게 주고받는 대화는 「- 」를 붙여 한 자막에 표시합니다"
                          : "화자 구분 모델이 모델 폴더(diarization)에 없어 사용할 수 없습니다")

                Picker("", selection: $vm.format) {
                    ForEach(OutFormat.allCases) { Text($0.label).tag($0) }
                }
                .labelsHidden()
                .fixedSize()

                Toggle("정밀", isOn: $vm.precise)
                    .disabled(!vm.hasMTModel)
                    .help(vm.hasMTModel
                          ? "번역 모델로 내용을 분석해 이름·용어를 찾아 다시 인식하고, 소리가 같은 인식 오류(展示→点字 등)를 고치며, 번역을 한 번 더 검수합니다. 품질이 좋아지는 대신 2~3배 느려집니다"
                          : "번역 모델(\(mtModel))이 없어 사용할 수 없습니다")

                Picker("CPU", selection: $vm.cpuLimit) {
                    ForEach([25, 50, 75, 100], id: \.self) { Text("\($0)%").tag($0) }
                }
                .fixedSize()
                .help("자막 만들 때 CPU 사용 상한 (전체 코어 대비). 음성 인식·번역은 주로 GPU를 써서 영향이 적고, 화자 구분 단계 속도에 영향을 줍니다")

                Toggle("넣으면 바로 시작", isOn: $vm.autoStart)

                Spacer()

                Menu("정리") {
                    Button("완료된 항목 지우기") { vm.clearDone() }
                    Button("모두 지우기") { vm.clearAll() }
                }
                .fixedSize()
                .disabled(vm.items.isEmpty)

                if vm.isRunning {
                    Button(role: .cancel) { vm.cancel() } label: {
                        Label("중지", systemImage: "stop.fill").frame(minWidth: 70)
                    }
                    .controlSize(.large)
                } else {
                    Button { vm.startAll() } label: {
                        Label("시작", systemImage: "play.fill").frame(minWidth: 70)
                    }
                    .controlSize(.large)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(vm.pendingCount == 0 || vm.setupError != nil)
                }
            }
        }
    }

    private var summary: String {
        let total = vm.items.count
        guard total > 0 else { return "파일 없음" }
        return "\(vm.doneCount)/\(total) 완료 · \(Int(vm.overallProgress * 100))%"
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Finder에서 앱 아이콘/Dock 아이콘 위로 파일을 끌어다 놓거나 "다음으로 열기"
    func application(_ application: NSApplication, open urls: [URL]) {
        Task { @MainActor in SubtitleModel.shared.add(urls: urls) }
    }
}

@main
struct SubtitleApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        Window("자막 생성기", id: "main") {
            ContentView()
                .frame(minWidth: 860, minHeight: 440)
        }
        .windowResizability(.contentMinSize)
    }
}
