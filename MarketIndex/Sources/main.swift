// 시장 지표 — 환율(USD/KRW)·금·은·달러 인덱스 추이를 보여주는 macOS 앱
// (예전 Flutter 앱 market_index 를 SwiftUI 로 옮긴 것)
//
// 데이터 출처
//   - USD/KRW, 금, 은: 네이버 증권 시세 API (m.stock.naver.com)
//   - 달러 인덱스: FRED API (DTWEXAFEGS) — API 키는 설정 화면에서 입력 (UserDefaults "FREDAPIKey")
// 저장 위치: ~/Library/Application Support/MarketIndex/market_index.sq3

import SwiftUI
import Charts
import SQLite3
import AppKit

// MARK: - 색상

private func dynamicColor(_ light: (Double, Double, Double), dark: (Double, Double, Double)) -> Color {
    Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let c = isDark ? dark : light
        return NSColor(srgbRed: c.0 / 255, green: c.1 / 255, blue: c.2 / 255, alpha: 1)
    })
}

enum ChartColor {
    static let gold = dynamicColor((194, 149, 0), dark: (232, 186, 40))
    static let silver = dynamicColor((87, 95, 102), dark: (170, 180, 190))
    static let dollarIndex = dynamicColor((6, 80, 42), dark: (70, 190, 120))
    static let ratio = dynamicColor((107, 180, 241), dark: (107, 180, 241))
    static let usdKrw = dynamicColor((233, 131, 75), dark: (240, 145, 90))
}

// MARK: - 날짜

enum Day {
    static let calendar = Calendar(identifier: .gregorian)

    static let isoFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = calendar
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static let axisFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yy.MM"
        return f
    }()

    static func string(_ d: Date) -> String { isoFormatter.string(from: d) }
    static func date(_ s: String) -> Date? { isoFormatter.date(from: s) }
    static var today: Date { calendar.startOfDay(for: Date()) }
    static func adding(days: Int, to d: Date) -> Date { calendar.date(byAdding: .day, value: days, to: d)! }

    /// 크롤링 하한선 (원래 앱과 동일)
    static let cutoff = date("2021-01-01")!
}

// MARK: - 모델

struct Point: Identifiable {
    let date: Date
    let value: Double
    var id: Date { date }
}

struct FinancialData {
    var usdKrw: [Point] = []
    var gold: [Point] = []
    var silver: [Point] = []
    var dollarIndex: [Point] = []
    var ratio: [Point] = []

    static func average(_ p: [Point]) -> Double {
        p.isEmpty ? 0 : p.reduce(0) { $0 + $1.value } / Double(p.count)
    }
}

enum Series: String, CaseIterable {
    case usdKrw = "usd_krw", gold, silver, dollarIndex = "dollar_index"

    var table: String { rawValue }
    var column: String { self == .usdKrw ? "rate" : "price" }
    var label: String {
        switch self {
        case .usdKrw: "USD/KRW"
        case .gold: "금"
        case .silver: "은"
        case .dollarIndex: "달러 인덱스"
        }
    }
}

struct AppError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

// MARK: - SQLite

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

final class SQLiteDB {
    private var db: OpaquePointer?

    init(path: String) throws {
        guard sqlite3_open(path, &db) == SQLITE_OK else {
            throw AppError(message: "데이터베이스를 열 수 없습니다: \(path)")
        }
        for s in Series.allCases {
            exec("CREATE TABLE IF NOT EXISTS \(s.table) (date TEXT PRIMARY KEY, \(s.column) REAL NOT NULL)")
        }
    }

    deinit { sqlite3_close(db) }

    private func exec(_ sql: String) {
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    func latestDate(_ s: Series) -> Date? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT MAX(date) FROM \(s.table)", -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW, let c = sqlite3_column_text(stmt, 0) else { return nil }
        return Day.date(String(cString: c))
    }

    func save(_ s: Series, _ rows: [(String, Double)]) {
        guard !rows.isEmpty else { return }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO \(s.table) (date, \(s.column)) VALUES (?, ?)", -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        exec("BEGIN")
        for (d, v) in rows {
            sqlite3_bind_text(stmt, 1, d, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 2, v)
            sqlite3_step(stmt)
            sqlite3_reset(stmt)
        }
        exec("COMMIT")
    }

    func load(_ s: Series, since: String) -> [Point] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT date, \(s.column) FROM \(s.table) WHERE date >= ? ORDER BY date ASC", -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, since, -1, SQLITE_TRANSIENT)
        var out: [Point] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let c = sqlite3_column_text(stmt, 0), let d = Day.date(String(cString: c)) else { continue }
            out.append(Point(date: d, value: sqlite3_column_double(stmt, 1)))
        }
        return out
    }
}

// MARK: - 수집 (네이버 금융 / FRED)

enum Crawler {
    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36"

    static func fetch(_ url: URL) async throws -> Data {
        var req = URLRequest(url: url)
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 20
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw AppError(message: "HTTP \(code): \(url.host ?? "")") }
        return data
    }

    private struct NaverResponse: Decodable {
        struct Price: Decodable { let localTradedAt: String; let closePrice: String }
        let isSuccess: Bool
        let result: [Price]
    }

    /// 네이버 증권 시세 API (예전 finance.naver.com 일별 시세 페이지는 2026년에 폐지됨 — HTTP 410)
    /// 최신 페이지부터 거슬러 올라가며 latest 이후 데이터만 수집
    static func naver(_ s: Series, latest: Date?, progress: (String) async -> Void) async throws -> [(String, Double)] {
        let (category, code): (String, String) = switch s {
        case .usdKrw: ("exchange", "FX_USDKRW")
        case .gold: ("metals", "GCcv1")
        case .silver: ("metals", "SIcv1")
        case .dollarIndex: ("", "")
        }
        let today = Day.today

        var out: [(String, Double)] = []
        var seen = Set<String>()
        var page = 1
        pages: while true {
            await progress("\(s.label) 데이터 수집 중… (\(page)페이지)")
            let url = URL(string: "https://m.stock.naver.com/front-api/marketIndex/prices?category=\(category)&reutersCode=\(code)&page=\(page)&pageSize=60")!
            let resp = try JSONDecoder().decode(NaverResponse.self, from: try await fetch(url))
            if !resp.isSuccess || resp.result.isEmpty { break }

            var added = 0
            for p in resp.result {
                let ds = String(p.localTradedAt.prefix(10))      // "2026-11-27" 또는 "2026-11-27T16:00:00-06:00"
                guard let d = Day.date(ds),
                      let v = Double(p.closePrice.replacingOccurrences(of: ",", with: "")) else { continue }
                if d >= today { continue }                       // 오늘(장중) 값은 제외
                if let latest, d <= latest { break pages }       // 이미 저장된 날짜까지 도달
                if d < Day.cutoff { break pages }
                if seen.insert(ds).inserted {
                    out.append((ds, v))
                    added += 1
                }
            }
            if added == 0 { break }
            page += 1
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        return out
    }

    private struct FredResponse: Decodable {
        struct Observation: Decodable { let date: String; let value: String }
        let observations: [Observation]
    }

    /// FRED 달러 인덱스 (Nominal Advanced Foreign Economies U.S. Dollar Index)
    static func fred(apiKey: String, latest: Date?) async throws -> [(String, Double)] {
        let start = latest.map { Day.adding(days: 1, to: $0) } ?? Day.cutoff
        let end = Day.adding(days: -1, to: Day.today)
        guard start <= end else { return [] }

        var c = URLComponents(string: "https://api.stlouisfed.org/fred/series/observations")!
        c.queryItems = [
            .init(name: "series_id", value: "DTWEXAFEGS"),
            .init(name: "api_key", value: apiKey),
            .init(name: "file_type", value: "json"),
            .init(name: "observation_start", value: Day.string(start)),
            .init(name: "observation_end", value: Day.string(end)),
            .init(name: "frequency", value: "d"),
        ]
        let data: Data
        do {
            data = try await fetch(c.url!)
        } catch let e as AppError where e.message.hasPrefix("HTTP 400") {
            throw AppError(message: "FRED API 키가 올바르지 않습니다.")
        }
        let resp = try JSONDecoder().decode(FredResponse.self, from: data)
        return resp.observations.compactMap { o in
            guard o.value != ".", let v = Double(o.value), let d = Day.date(o.date),
                  d >= Day.cutoff, latest.map({ d > $0 }) ?? true else { return nil }
            return (o.date, v)
        }
    }
}

// MARK: - 저장소

actor Store {
    static let directory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("MarketIndex", isDirectory: true)
    }()
    static var dbURL: URL { directory.appendingPathComponent("market_index.sq3") }

    private let db: SQLiteDB

    init() throws {
        try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        db = try SQLiteDB(path: Self.dbURL.path)
    }

    /// 최신 데이터 수집 후 저장. 실패한 항목은 경고 문구로 돌려줌
    func update(fredAPIKey: String, progress: @escaping @Sendable (String) async -> Void) async -> [String] {
        var warnings: [String] = []
        let yesterday = Day.adding(days: -1, to: Day.today)

        for s in Series.allCases {
            let latest = db.latestDate(s)
            if let latest, latest >= yesterday { continue }   // 어제 데이터까지 있으면 생략
            do {
                let rows: [(String, Double)]
                if s == .dollarIndex {
                    let key = fredAPIKey.trimmingCharacters(in: .whitespaces)
                    guard !key.isEmpty else {
                        warnings.append("FRED API 키가 없어 달러 인덱스를 업데이트하지 못했습니다. (설정에서 입력)")
                        continue
                    }
                    await progress("달러 인덱스 데이터 수집 중…")
                    rows = try await Crawler.fred(apiKey: key, latest: latest)
                } else {
                    rows = try await Crawler.naver(s, latest: latest, progress: progress)
                }
                db.save(s, rows)
            } catch {
                warnings.append("\(s.label) 업데이트 실패: \(error.localizedDescription)")
            }
        }
        return warnings
    }

    func load(months: Int) -> FinancialData {
        let since = Day.string(Day.adding(days: -months * 30, to: Date()))
        var d = FinancialData()
        d.usdKrw = db.load(.usdKrw, since: since)
        d.gold = db.load(.gold, since: since)
        d.silver = db.load(.silver, since: since)
        d.dollarIndex = db.load(.dollarIndex, since: since)

        // 금/은 비율: 두 값이 모두 있는 날짜만
        let silverByDate = Dictionary(d.silver.map { ($0.date, $0.value) }, uniquingKeysWith: { a, _ in a })
        d.ratio = d.gold.compactMap { g in
            guard let s = silverByDate[g.date], s != 0 else { return nil }
            return Point(date: g.date, value: g.value / s)
        }
        return d
    }
}

// MARK: - 화면 상태

@MainActor
final class MarketModel: ObservableObject {
    static let periodOptions: [(months: Int, label: String)] = [
        (3, "3개월"), (6, "6개월"), (12, "12개월"), (24, "24개월"), (36, "36개월 (기본)"), (999, "전체 기간"),
    ]

    @Published var months = 36
    @Published var data: FinancialData?
    @Published var isUpdating = false
    @Published var status = ""
    @Published var error: String?
    @Published var warnings: [String] = []

    private var store: Store?

    var title: String {
        "환율 및 원자재 \(months == 999 ? "모든" : "\(months)개월") 데이터 현황"
    }

    private func openStore() throws -> Store {
        if let store { return store }
        let s = try Store()
        store = s
        return s
    }

    /// DB에 있는 데이터를 먼저 보여주고, 최신 데이터를 수집한 뒤 다시 그림
    func refresh() async {
        guard !isUpdating else { return }
        isUpdating = true
        defer { isUpdating = false; status = "" }
        error = nil
        do {
            let store = try openStore()
            data = await store.load(months: months == 999 ? 9999 : months)
            status = "데이터 업데이트 중…"
            let key = UserDefaults.standard.string(forKey: "FREDAPIKey") ?? ""
            warnings = await store.update(fredAPIKey: key) { @MainActor [weak self] msg in
                self?.status = msg
            }
            data = await store.load(months: months == 999 ? 9999 : months)
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// 기간만 바꿀 때는 DB에서 다시 읽기만 함
    func setMonths(_ m: Int) async {
        months = m
        guard let store = try? openStore() else { return }
        data = await store.load(months: m == 999 ? 9999 : m)
    }
}

// MARK: - 공통 뷰

struct CardBackground: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color(nsColor: .controlBackgroundColor))
                    .shadow(color: .black.opacity(0.15), radius: 3, y: 1)
            )
    }
}

extension View {
    func card() -> some View { modifier(CardBackground()) }
}

struct LegendItem: View {
    let color: Color
    let label: String
    var body: some View {
        HStack(spacing: 4) {
            Rectangle().fill(color).frame(width: 16, height: 2)
            Text(label).font(.system(size: 12))
        }
    }
}

private func fmt(_ v: Double, _ digits: Int) -> String { String(format: "%.\(digits)f", v) }

private func nearest(_ points: [Point], to date: Date) -> Point? {
    points.min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }
}

/// 위아래 10% 여유를 둔 Y 범위 (값이 모두 같으면 ±1)
private func paddedRange(_ points: [Point], minSpan: Double = 0) -> (Double, Double) {
    let vals = points.map(\.value)
    let lo = vals.min() ?? 0, hi = vals.max() ?? 1
    var a = lo - (hi - lo) * 0.1, b = hi + (hi - lo) * 0.1
    if b - a < 1e-9 { a -= 1; b += 1 }
    if b - a < minSpan { b = a + minSpan }
    return (a, b)
}

private func ticks(_ lo: Double, _ hi: Double, count: Int = 5) -> [Double] {
    (0...count).map { lo + (hi - lo) * Double($0) / Double(count) }
}

/// 마우스 위치의 날짜를 구하는 투명 오버레이
struct HoverOverlay: View {
    let proxy: ChartProxy
    @Binding var hoverDate: Date?
    var body: some View {
        GeometryReader { geo in
            Rectangle().fill(.clear).contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let loc):
                        guard let frame = proxy.plotFrame else { return }
                        let x = loc.x - geo[frame].origin.x
                        hoverDate = proxy.value(atX: x, as: Date.self)
                    case .ended:
                        hoverDate = nil
                    }
                }
        }
    }
}

struct TooltipLine: Identifiable {
    let label: String
    let text: String
    let color: Color
    var id: String { label }
}

struct Tooltip: View {
    let date: Date
    let lines: [TooltipLine]
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(Day.string(date)).font(.caption.bold()).foregroundStyle(.secondary)
            ForEach(lines) { l in
                Text("\(l.label): \(l.text)").font(.caption.bold()).foregroundStyle(l.color)
            }
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 6).fill(.regularMaterial))
    }
}

// MARK: - 차트: 두 개의 Y축

struct SeriesSpec {
    let name: String
    let axisTitle: String
    let color: Color
    let points: [Point]
    let axisDigits: Int
    let tooltipDigits: Int
}

struct DualAxisChart: View {
    let title: String
    let primary: SeriesSpec      // 왼쪽 축 (실제 스케일)
    let secondary: SeriesSpec    // 오른쪽 축 (왼쪽 스케일로 변환해서 그림)
    @State private var hoverDate: Date?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            if primary.points.isEmpty || secondary.points.isEmpty {
                Text("\(primary.name) 또는 \(secondary.name) 데이터를 불러올 수 없습니다.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                chart
            }
        }
        .card()
    }

    private var chart: some View {
        let (pMin, pMax) = paddedRange(primary.points)
        let (sMin, sMax) = paddedRange(secondary.points)
        let toPrimary = { (s: Double) in (s - sMin) * (pMax - pMin) / (sMax - sMin) + pMin }
        let toSecondary = { (p: Double) in (p - pMin) * (sMax - sMin) / (pMax - pMin) + sMin }
        let allDates = primary.points.map(\.date) + secondary.points.map(\.date)
        let xDomain = allDates.min()!...allDates.max()!
        let yTicks = ticks(pMin, pMax)
        let hp = hoverDate.flatMap { nearest(primary.points, to: $0) }
        let hs = hoverDate.flatMap { nearest(secondary.points, to: $0) }

        return VStack(spacing: 6) {
            HStack {
                Text(primary.axisTitle).foregroundStyle(primary.color)
                Spacer()
                Text(secondary.axisTitle).foregroundStyle(secondary.color)
            }
            .font(.system(size: 12, weight: .bold))

            Chart {
                ForEach(primary.points) { p in
                    LineMark(x: .value("날짜", p.date), y: .value("값", p.value), series: .value("계열", primary.name))
                        .foregroundStyle(primary.color)
                        .interpolationMethod(.monotone)
                        .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round))
                }
                ForEach(secondary.points) { p in
                    LineMark(x: .value("날짜", p.date), y: .value("값", toPrimary(p.value)), series: .value("계열", secondary.name))
                        .foregroundStyle(secondary.color)
                        .interpolationMethod(.monotone)
                        .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round))
                }
                if let hp, let hs {
                    RuleMark(x: .value("날짜", hp.date))
                        .foregroundStyle(Color.secondary.opacity(0.6))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [5, 5]))
                        .annotation(position: .top, spacing: 0, overflowResolution: .init(x: .fit(to: .plot), y: .fit(to: .plot))) {
                            Tooltip(date: hp.date, lines: [
                                TooltipLine(label: primary.name, text: fmt(hp.value, primary.tooltipDigits), color: primary.color),
                                TooltipLine(label: secondary.name, text: fmt(hs.value, secondary.tooltipDigits), color: secondary.color),
                            ])
                        }
                    PointMark(x: .value("날짜", hp.date), y: .value("값", hp.value))
                        .foregroundStyle(primary.color).symbolSize(60)
                    PointMark(x: .value("날짜", hs.date), y: .value("값", toPrimary(hs.value)))
                        .foregroundStyle(secondary.color).symbolSize(60)
                }
            }
            .chartLegend(.hidden)
            .chartXScale(domain: xDomain)
            .chartYScale(domain: pMin...pMax)
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 6)) { v in
                    AxisTick()
                    AxisValueLabel {
                        if let d = v.as(Date.self) { Text(Day.axisFormatter.string(from: d)).bold() }
                    }
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading, values: yTicks) { v in
                    AxisTick()
                    AxisValueLabel {
                        if let y = v.as(Double.self) {
                            Text(fmt(y, primary.axisDigits)).bold().foregroundStyle(primary.color)
                        }
                    }
                }
                AxisMarks(position: .trailing, values: yTicks) { v in
                    AxisTick()
                    AxisValueLabel {
                        if let y = v.as(Double.self) {
                            Text(fmt(toSecondary(y), secondary.axisDigits)).bold().foregroundStyle(secondary.color)
                        }
                    }
                }
            }
            .chartPlotStyle { $0.border(Color.secondary.opacity(0.6), width: 1) }
            .chartOverlay { proxy in HoverOverlay(proxy: proxy, hoverDate: $hoverDate) }
            .aspectRatio(1.7, contentMode: .fit)

            HStack(spacing: 40) {
                LegendItem(color: primary.color, label: primary.name)
                LegendItem(color: secondary.color, label: secondary.name)
            }
            .frame(maxWidth: .infinity)
        }
    }
}

// MARK: - 차트: 금/은 비율

struct RatioChart: View {
    let points: [Point]
    @State private var hoverDate: Date?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Gold/Silver Ratio").font(.headline)
            if points.isEmpty {
                Text("금/은 비율 데이터를 불러올 수 없습니다.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                chart
            }
        }
        .card()
    }

    private var chart: some View {
        let (lo, hi) = paddedRange(points, minSpan: 1)
        let hp = hoverDate.flatMap { nearest(points, to: $0) }

        return VStack(spacing: 6) {
            Chart {
                ForEach(points) { p in
                    LineMark(x: .value("날짜", p.date), y: .value("비율", p.value))
                        .foregroundStyle(ChartColor.ratio)
                        .interpolationMethod(.monotone)
                        .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round))
                }
                if let hp {
                    RuleMark(x: .value("날짜", hp.date))
                        .foregroundStyle(Color.secondary.opacity(0.6))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [5, 5]))
                        .annotation(position: .top, spacing: 0, overflowResolution: .init(x: .fit(to: .plot), y: .fit(to: .plot))) {
                            Tooltip(date: hp.date, lines: [
                                TooltipLine(label: "비율", text: fmt(hp.value, 2), color: ChartColor.ratio),
                            ])
                        }
                    PointMark(x: .value("날짜", hp.date), y: .value("비율", hp.value))
                        .foregroundStyle(ChartColor.ratio).symbolSize(60)
                }
            }
            .chartLegend(.hidden)
            .chartXScale(domain: points.first!.date...points.last!.date)
            .chartYScale(domain: lo...hi)
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 6)) { v in
                    AxisTick()
                    AxisValueLabel {
                        if let d = v.as(Date.self) { Text(Day.axisFormatter.string(from: d)).bold() }
                    }
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading, values: ticks(lo, hi)) { v in
                    AxisTick()
                    AxisValueLabel {
                        if let y = v.as(Double.self) { Text(fmt(y, 1)).bold().foregroundStyle(ChartColor.ratio) }
                    }
                }
            }
            .chartPlotStyle { $0.border(Color.secondary.opacity(0.6), width: 1) }
            .chartOverlay { proxy in HoverOverlay(proxy: proxy, hoverDate: $hoverDate) }
            .aspectRatio(1.7, contentMode: .fit)

            LegendItem(color: ChartColor.ratio, label: "Gold/Silver Ratio")
                .frame(maxWidth: .infinity)
        }
    }
}

// MARK: - 평균 지표 표

struct MetricsCard: View {
    let data: FinancialData

    var body: some View {
        let items: [(String, Double)] = [
            ("USD/KRW 평균", FinancialData.average(data.usdKrw)),
            ("금 가격 평균\n(USD/OZS)", FinancialData.average(data.gold)),
            ("은 가격 평균\n(USD/OZS)", FinancialData.average(data.silver)),
            ("달러 인덱스 평균", FinancialData.average(data.dollarIndex)),
            ("금/은 비율 평균", FinancialData.average(data.ratio)),
        ]
        VStack(alignment: .leading, spacing: 8) {
            Text("평균 지표").font(.headline)
            Divider()
            Grid(horizontalSpacing: 8, verticalSpacing: 8) {
                GridRow {
                    ForEach(items, id: \.0) { item in
                        Text(item.0)
                            .font(.system(size: 13, weight: .bold))
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity)
                    }
                }
                Divider().gridCellUnsizedAxes(.horizontal)
                GridRow {
                    ForEach(items, id: \.0) { item in
                        Text(fmt(item.1, 2))
                            .font(.system(size: 15, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity)
                    }
                }
            }
        }
        .card()
    }
}

// MARK: - 설정

struct SettingsView: View {
    @AppStorage("FREDAPIKey") private var apiKey = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("설정").font(.title2.bold())
            VStack(alignment: .leading, spacing: 6) {
                Text("FRED API 키 (달러 인덱스)").font(.headline)
                SecureField("API 키", text: $apiKey).textFieldStyle(.roundedBorder)
                Link("fred.stlouisfed.org 에서 무료로 발급", destination: URL(string: "https://fred.stlouisfed.org/docs/api/api_key.html")!)
                    .font(.caption)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("데이터 파일").font(.headline)
                Text(Store.dbURL.path).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                Button("Finder에서 보기") {
                    NSWorkspace.shared.activateFileViewerSelecting([Store.dbURL])
                }
            }
            HStack {
                Spacer()
                Button("닫기") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}

// MARK: - 메인 화면

struct ContentView: View {
    @EnvironmentObject var model: MarketModel
    @State private var showSettings = false

    var body: some View {
        Group {
            if let data = model.data {
                ScrollView {
                    VStack(spacing: 20) {
                        ForEach(model.warnings, id: \.self) { w in
                            Label(w, systemImage: "exclamationmark.triangle.fill")
                                .font(.callout)
                                .foregroundStyle(.orange)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        MetricsCard(data: data)
                        DualAxisChart(
                            title: "Gold vs Silver Prices",
                            primary: SeriesSpec(name: "Gold Price", axisTitle: "Gold Price (USD/OZS)", color: ChartColor.gold,
                                                points: data.gold, axisDigits: 0, tooltipDigits: 0),
                            secondary: SeriesSpec(name: "Silver Price", axisTitle: "Silver Price (USD/OZS)", color: ChartColor.silver,
                                                  points: data.silver, axisDigits: 1, tooltipDigits: 2)
                        )
                        RatioChart(points: data.ratio)
                        DualAxisChart(
                            title: "Gold Price vs Dollar Index",
                            primary: SeriesSpec(name: "Gold Price", axisTitle: "Gold Price (USD/OZS)", color: ChartColor.gold,
                                                points: data.gold, axisDigits: 0, tooltipDigits: 0),
                            secondary: SeriesSpec(name: "Dollar Index", axisTitle: "Dollar Index", color: ChartColor.dollarIndex,
                                                  points: data.dollarIndex, axisDigits: 1, tooltipDigits: 1)
                        )
                        DualAxisChart(
                            title: "USD/KRW vs Dollar Index",
                            primary: SeriesSpec(name: "USD/KRW", axisTitle: "USD/KRW", color: ChartColor.usdKrw,
                                                points: data.usdKrw, axisDigits: 0, tooltipDigits: 0),
                            secondary: SeriesSpec(name: "Dollar Index", axisTitle: "Dollar Index", color: ChartColor.dollarIndex,
                                                  points: data.dollarIndex, axisDigits: 1, tooltipDigits: 1)
                        )
                    }
                    .padding(16)
                }
            } else if let error = model.error {
                VStack(spacing: 16) {
                    Image(systemName: "exclamationmark.circle.fill").font(.system(size: 50)).foregroundStyle(.red)
                    Text("데이터 로드 오류: \(error)")
                    Button("다시 시도") { Task { await model.refresh() } }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 16) {
                    ProgressView()
                    Text(model.status.isEmpty ? "데이터 업데이트 및 로드 중..." : model.status)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .overlay(alignment: .bottom) {
            if model.isUpdating && model.data != nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(model.status).font(.callout)
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(Capsule().fill(.regularMaterial))
                .padding(.bottom, 14)
            }
        }
        .navigationTitle(model.title)
        .toolbar {
            ToolbarItemGroup {
                Menu {
                    ForEach(MarketModel.periodOptions, id: \.months) { opt in
                        Button {
                            Task { await model.setMonths(opt.months) }
                        } label: {
                            if opt.months == model.months {
                                Label(opt.label, systemImage: "checkmark")
                            } else {
                                Text(opt.label)
                            }
                        }
                    }
                } label: {
                    Label("조회 기간 선택", systemImage: "calendar")
                }
                .help("조회 기간 선택")

                Button {
                    Task { await model.refresh() }
                } label: {
                    Label("데이터 새로고침", systemImage: "arrow.clockwise")
                }
                .help("데이터 새로고침")
                .disabled(model.isUpdating)
                .keyboardShortcut("r")

                Button {
                    showSettings = true
                } label: {
                    Label("설정", systemImage: "gearshape")
                }
                .help("설정")
            }
        }
        .sheet(isPresented: $showSettings) { SettingsView() }
        .task { await model.refresh() }
    }
}

// MARK: - 앱

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct MarketIndexApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = MarketModel()

    var body: some Scene {
        Window("시장 지표", id: "main") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 620, minHeight: 600)
        }
        .defaultSize(width: 700, height: 900)
    }
}
