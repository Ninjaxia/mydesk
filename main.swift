// My desk — macOS 桌面卡片（无底板时钟 / 事件 / 提醒 / 月历 / 音乐 / 自选股票）
// 简洁大气：毛玻璃卡片 / 圆角 / 柔和阴影 / 右侧纵排
// 桌面中间大时钟(居中·可调大小小/中/大/特大·阴影) / 右侧：未来7天事件 / 提醒事项 / 月历
// 所有版块(中间时钟/事件/提醒/月历)可拖动、右键或菜单锁定解锁、锁定后不可拖、位置持久化；菜单一键恢复默认布局
import AppKit
import SwiftUI
import EventKit
import CoreLocation

// MARK: - 配置持久化
struct CardConfig: Codable {
    var visible: Bool = true
    var locked: Bool = false
    var x: Double = 0
    var y: Double = 0
    var placed: Bool = false
}
struct AppConfig: Codable {
    var cards: [String: CardConfig] = [:]
    var clockScale: Double = 1.0
    var clockShadow: Bool = true
    var stockSymbol: String? = "sz000001" // 自选股票代码（带市场前缀，如 sz000001 / sh600000），改 config.json 后重启生效
    var fallbackCity: String? = "北京" // 定位与 IP 定位都失败时的天气城市，可在 config.json 改
    var fallbackLatitude: Double? = 39.904
    var fallbackLongitude: Double? = 116.407
    var calendarHeightV2: Bool? = nil // 月历加高迁移标记（可选，兼容旧配置）
}

enum CardID: String, CaseIterable {
    case clock, events, reminders, calendar, music, stock
    var title: String {
        switch self {
        case .clock: return "时钟"
        case .events: return "未来7天"
        case .reminders: return "提醒事项"
        case .calendar: return "月历"
        case .music: return "音乐播放"
        case .stock: return "自选股票"
        }
    }
    var size: NSSize {
        switch self {
        case .clock: return NSSize(width: 760, height: 380) // 桌面中间大时钟基准尺寸，随clockScale缩放窗口
        case .events: return NSSize(width: 320, height: 196)
        case .reminders: return NSSize(width: 320, height: 214)
        case .calendar: return NSSize(width: 320, height: 430) // 含翻月箭头+事件列表
        case .music: return NSSize(width: 320, height: 252) // 月历下方：封面/歌词/控制/进度，无底板
        case .stock: return NSSize(width: 320, height: 118) // 音乐卡下方：自选股票实时动态，无底板
        }
    }
}

// MARK: - 数据层
final class DeskStore: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var now = Date()
    @Published var events: [EKEvent] = []
    @Published var monthEvents: [EKEvent] = [] // 月历当前显示月份的全部事件
    @Published var calendarMonthOffset = 0 // 月历翻月偏移（0=本月）
    @Published var calendarSelectedDay: Int? = nil
    private var loadedMonthStart: Date?
    @Published var reminders: [EKReminder] = []
    @Published var config = AppConfig()
    @Published var weatherText = "天气获取中…"
    @Published var diskText = "" // 磁盘可用容量：只要数字+G（如186G），无文字标签
    // Apple Music 正在播放
    @Published var musicTitle = ""
    @Published var musicArtist = ""
    @Published var musicAlbum = ""
    @Published var musicState = "stopped" // playing / paused / stopped
    @Published var musicPosition: Double = 0
    @Published var musicDuration: Double = 0
    @Published var musicArtwork: NSImage? = nil
    @Published var lyricCurrent = ""
    @Published var lyricNext = ""
    private var musicKey = ""
    private var lyricLines: [(time: Double, text: String)] = []
    private var lyricCache: [String: [(time: Double, text: String)]] = [:]
    private var musicPollBusy = false
    private let musicQueue = DispatchQueue(label: "mydesk.music", qos: .utility)
    // 自选股票实时动态（代码在 config.json 的 stockSymbol 配置，默认示例 sz000001）
    @Published var stockName = "自选股票"
    @Published var stockCode = "000001"
    @Published var stockPrice: Double? = nil
    @Published var stockChangePct: Double? = nil
    @Published var stockChangeAmt: Double? = nil
    @Published var stockQuoteTime = "" // 行情时间（接口返回）
    @Published var stockStatus = "行情获取中…"
    private var stockLastFetch: Date? = nil
    private var stockInFlight = false
    private let locationManager = CLLocationManager()
    private var weatherInFlight = false
    let ek = EKEventStore()
    private var timer: Timer?

    override init() { super.init(); loadConfig() }

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.now = Date()
        }
        requestAccessAndRefresh()
        Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        startWeather()
        Timer.scheduledTimer(withTimeInterval: 1800, repeats: true) { [weak self] _ in
            self?.refreshWeatherLocation()
        }
        refreshDisk()
        startMusicPolling()
        startStockPolling()
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.refreshDisk()
        }
    }

    // MARK: 磁盘可用容量（读启动盘真实值，与访达“可用”一致：含可清除空间）
    func refreshDisk() {
        let url = URL(fileURLWithPath: "/")
        if let vals = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let bytes = vals.volumeAvailableCapacityForImportantUsage {
            diskText = "\(Int(Double(bytes) / 1_000_000_000))G"
        }
    }

    // MARK: 天气（所在地：定位优先，失败 IP 定位，再失败用 config.json 的 fallback 城市并注明）
    func startWeather() {
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyKilometer
        locationManager.requestWhenInUseAuthorization()
        refreshWeatherLocation()
    }
    func refreshWeatherLocation() {
        switch locationManager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            locationManager.requestLocation()
        case .denied, .restricted:
            fallbackWeatherByIP()
        default:
            // 未决定：等授权回调；10秒后仍无结果则IP定位兜底
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
                guard let self, self.weatherText == "天气获取中…" else { return }
                self.fallbackWeatherByIP()
            }
        }
    }
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            manager.requestLocation()
        case .denied, .restricted:
            fallbackWeatherByIP()
        default:
            break
        }
    }
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { fallbackWeatherByIP(); return }
        CLGeocoder().reverseGeocodeLocation(loc) { [weak self] placemarks, _ in
            let city = placemarks?.first?.locality
                ?? placemarks?.first?.administrativeArea
                ?? "所在地"
            self?.fetchWeather(lat: loc.coordinate.latitude, lon: loc.coordinate.longitude,
                               city: city, note: "")
        }
    }
    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        fallbackWeatherByIP()
    }
    private func fallbackWeatherByIP() {
        guard !weatherInFlight else { return }
        weatherInFlight = true
        struct IPInfo: Decodable { let city: String?; let latitude: Double?; let longitude: Double? }
        guard let url = URL(string: "https://ipapi.co/json/") else {
            weatherInFlight = false
            fetchWeather(lat: config.fallbackLatitude ?? 39.904, lon: config.fallbackLongitude ?? 116.407, city: config.fallbackCity ?? "北京", note: "默认")
            return
        }
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.weatherInFlight = false
                if let data, let info = try? JSONDecoder().decode(IPInfo.self, from: data),
                   let lat = info.latitude, let lon = info.longitude {
                    let city = info.city ?? "所在地"
                    self.fetchWeather(lat: lat, lon: lon, city: city, note: "IP定位")
                } else {
                    self.fetchWeather(lat: config.fallbackLatitude ?? 39.904, lon: config.fallbackLongitude ?? 116.407, city: config.fallbackCity ?? "北京", note: "默认")
                }
            }
        }.resume()
    }
    private func fetchWeather(lat: Double, lon: Double, city: String, note: String) {
        struct Resp: Decodable {
            struct Current: Decodable { let temperature_2m: Double; let weather_code: Int }
            let current: Current
        }
        let urlStr = "https://api.open-meteo.com/v1/forecast?latitude=\(lat)&longitude=\(lon)"
            + "&current=temperature_2m,weather_code&timezone=auto"
        guard let url = URL(string: urlStr) else { return }
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                if let data, let resp = try? JSONDecoder().decode(Resp.self, from: data) {
                    let label = note.isEmpty ? city : "\(city)（\(note)）"
                    self.weatherText = "\(label) · \(Int(resp.current.temperature_2m.rounded()))° · \(Self.weatherDesc(resp.current.weather_code))"
                } else if self.weatherText == "天气获取中…" {
                    self.weatherText = "\(city) · 天气暂不可用"
                }
            }
        }.resume()
    }
    static func weatherDesc(_ code: Int) -> String {
        switch code {
        case 0: return "晴"
        case 1: return "晴间多云"
        case 2: return "多云"
        case 3: return "阴"
        case 45, 48: return "雾"
        case 51, 53, 55: return "毛毛雨"
        case 56, 57: return "冻毛毛雨"
        case 61: return "小雨"
        case 63: return "中雨"
        case 65: return "大雨"
        case 66, 67: return "冻雨"
        case 71: return "小雪"
        case 73: return "中雪"
        case 75: return "大雪"
        case 77: return "雪粒"
        case 80: return "阵雨"
        case 81: return "中阵雨"
        case 82: return "暴雨"
        case 85, 86: return "阵雪"
        case 95: return "雷阵雨"
        case 96, 99: return "雷阵雨伴冰雹"
        default: return "天气\(code)"
        }
    }

    func requestAccessAndRefresh() {
        ek.requestFullAccessToEvents { [weak self] _, _ in
            DispatchQueue.main.async { self?.refresh() }
        }
        ek.requestFullAccessToReminders { [weak self] _, _ in
            DispatchQueue.main.async { self?.refreshReminders() }
        }
    }
    func refresh() {
        refreshEvents(); refreshReminders()
        if let m = loadedMonthStart { loadMonthEvents(monthStart: m) }
    }

    // 月历：加载某月全部系统日历事件（个人/工作/节假日等）
    func loadMonthEvents(monthStart: Date) {
        loadedMonthStart = monthStart
        let cal = Calendar.current
        guard let end = cal.date(byAdding: .month, value: 1, to: monthStart) else { return }
        let pred = ek.predicateForEvents(withStart: monthStart, end: end, calendars: nil)
        monthEvents = ek.events(matching: pred).sorted { $0.startDate < $1.startDate }
    }

    func refreshEvents() {
        let start = Calendar.current.startOfDay(for: Date())
        let end = Calendar.current.date(byAdding: .day, value: 7, to: start)!
        let pred = ek.predicateForEvents(withStart: start, end: end, calendars: nil)
        events = ek.events(matching: pred)
            .sorted { $0.startDate < $1.startDate }
            .prefix(6).map { $0 }
    }
    func refreshReminders() {
        let pred = ek.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: nil)
        ek.fetchReminders(matching: pred) { [weak self] list in
            DispatchQueue.main.async {
                self?.reminders = (list ?? []).prefix(5).map { $0 }
            }
        }
    }
    func addReminder(_ title: String) {
        let r = EKReminder(eventStore: ek)
        r.title = title
        r.calendar = ek.defaultCalendarForNewReminders()
        try? ek.save(r, commit: true)
        refreshReminders()
    }
    func completeReminder(_ r: EKReminder) {
        r.isCompleted = true
        try? ek.save(r, commit: true)
        refreshReminders()
    }


    // MARK: Apple Music 正在播放
    // 读 Music app 当前曲目/状态/进度/封面；串流歌词 AppleScript 拿不到（2026-12-29实测 lyrics 为空），
    // 改按歌名+歌手+专辑+时长联网匹配 LRCLIB 同步歌词。
    func startMusicPolling() {
        pollMusic()
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.pollMusic()
        }
    }
    private func runAppleScript(_ source: String) -> String? {
        var error: NSDictionary?
        guard let result = NSAppleScript(source: source)?.executeAndReturnError(&error), error == nil else {
            if let error { NSLog("My desk Music AppleScript 失败: %@", "\(error)") }
            return nil
        }
        return result.stringValue
    }
    func pollMusic() {
        guard !musicPollBusy else { return }
        let running = NSWorkspace.shared.runningApplications.contains {
            $0.bundleIdentifier == "com.apple.Music"
        }
        guard running else {
            if musicState != "stopped" || !musicTitle.isEmpty {
                musicState = "stopped"; musicTitle = ""; musicArtist = ""; musicAlbum = ""
                musicPosition = 0; musicDuration = 0; musicArtwork = nil
                lyricCurrent = ""; lyricNext = ""; musicKey = ""; lyricLines = []
            }
            return
        }
        musicPollBusy = true
        musicQueue.async { [weak self] in
            guard let self else { return }
            let sep = "\u{1f}"
            let script = """
            tell application "Music"
                set pstate to player state as string
                if pstate is "stopped" then return pstate
                set t to current track
                set sep to character id 31
                return pstate & sep & (name of t) & sep & (artist of t) & sep & (album of t) & sep & (duration of t) & sep & (player position)
            end tell
            """
            let out = self.runAppleScript(script)
            DispatchQueue.main.async {
                self.musicPollBusy = false
                guard let out else { return }
                let parts = out.components(separatedBy: sep)
                guard parts.count >= 6 else {
                    if parts.first == "stopped" {
                        self.musicState = "stopped"; self.musicPosition = 0
                    }
                    return
                }
                self.musicState = parts[0]
                self.musicTitle = parts[1]
                self.musicArtist = parts[2]
                self.musicAlbum = parts[3]
                self.musicDuration = Double(parts[4]) ?? 0
                self.musicPosition = Double(parts[5]) ?? 0
                let key = "\(parts[1])|\(parts[2])|\(parts[3])|\(Int(self.musicDuration.rounded()))"
                if key != self.musicKey {
                    self.musicKey = key
                    self.musicArtwork = nil
                    self.lyricLines = []
                    self.lyricCurrent = "歌词加载中…"
                    self.lyricNext = ""
                    self.fetchArtwork(forKey: key, title: parts[1], artist: parts[2])
                    self.fetchLyrics(forKey: key, title: parts[1], artist: parts[2],
                                     album: parts[3], duration: self.musicDuration)
                }
                self.updateLyricLines()
            }
        }
    }
    private func updateLyricLines() {
        guard !lyricLines.isEmpty else { return }
        var idx = -1
        for (i, line) in lyricLines.enumerated() {
            if line.time <= musicPosition + 0.2 { idx = i } else { break }
        }
        if idx < 0 {
            lyricCurrent = lyricLines.first?.text ?? ""
            lyricNext = lyricLines.count > 1 ? lyricLines[1].text : ""
        } else {
            lyricCurrent = lyricLines[idx].text
            lyricNext = idx + 1 < lyricLines.count ? lyricLines[idx + 1].text : ""
        }
    }
    private func fetchArtwork(forKey key: String, title: String, artist: String) {
        musicQueue.async { [weak self] in
            guard let self else { return }
            let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("MyDesk", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent("music-artwork.bin")
            let script = """
            tell application "Music"
                set t to current track
                if (count of artworks of t) > 0 then
                    set artData to data of artwork 1 of t
                    set f to open for access POSIX file "\(file.path)" with write permission
                    set eof of f to 0
                    write artData to f
                    close access f
                    return "ok"
                end if
                return "none"
            end tell
            """
            if self.runAppleScript(script) == "ok", let img = NSImage(contentsOf: file) {
                DispatchQueue.main.async {
                    if self.musicKey == key { self.musicArtwork = img }
                }
                return
            }
            // 串流曲目偶有 artwork 为空：用 iTunes Search 兜底封面
            var comps = URLComponents(string: "https://itunes.apple.com/search")!
            comps.queryItems = [
                URLQueryItem(name: "term", value: "\(title) \(artist)"),
                URLQueryItem(name: "entity", value: "song"),
                URLQueryItem(name: "limit", value: "5"),
                URLQueryItem(name: "country", value: "TW"),
            ]
            guard let url = comps.url else { return }
            URLSession.shared.dataTask(with: url) { data, _, _ in
                struct Resp: Decodable {
                    struct Item: Decodable { let trackName: String?; let artistName: String?; let artworkUrl100: String? }
                    let results: [Item]
                }
                guard let data, let resp = try? JSONDecoder().decode(Resp.self, from: data) else { return }
                let item = resp.results.first { $0.trackName == title } ?? resp.results.first
                guard let art100 = item?.artworkUrl100,
                      let artURL = URL(string: art100.replacingOccurrences(of: "100x100", with: "600x600"))
                else { return }
                URLSession.shared.dataTask(with: artURL) { imgData, _, _ in
                    guard let imgData, let img = NSImage(data: imgData) else { return }
                    DispatchQueue.main.async {
                        if self.musicKey == key { self.musicArtwork = img }
                    }
                }.resume()
            }.resume()
        }
    }
    private func fetchLyrics(forKey key: String, title: String, artist: String, album: String, duration: Double) {
        if let cached = lyricCache[key] {
            lyricLines = cached
            if cached.isEmpty { lyricCurrent = "暂无同步歌词"; lyricNext = "" }
            updateLyricLines()
            return
        }
        var comps = URLComponents(string: "https://lrclib.net/api/get")!
        comps.queryItems = [
            URLQueryItem(name: "track_name", value: title),
            URLQueryItem(name: "artist_name", value: artist),
            URLQueryItem(name: "album_name", value: album),
            URLQueryItem(name: "duration", value: String(Int(duration.rounded()))),
        ]
        guard let url = comps.url else { return }
        var req = URLRequest(url: url)
        req.setValue("MyDesk/1.0 (macOS desktop widget)", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 15
        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            struct Resp: Decodable { let syncedLyrics: String? }
            var lines: [(time: Double, text: String)] = []
            if let data, let resp = try? JSONDecoder().decode(Resp.self, from: data),
               let synced = resp.syncedLyrics {
                lines = Self.parseLRC(synced)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.lyricCache[key] = lines
                guard self.musicKey == key else { return }
                self.lyricLines = lines
                if lines.isEmpty { self.lyricCurrent = "暂无同步歌词"; self.lyricNext = "" }
                self.updateLyricLines()
            }
        }.resume()
    }
    static func parseLRC(_ lrc: String) -> [(time: Double, text: String)] {
        var out: [(time: Double, text: String)] = []
        let pattern = #"\[(\d+):(\d+(?:\.\d+)?)\]"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return out }
        for raw in lrc.components(separatedBy: .newlines) {
            let ns = raw as NSString
            let matches = regex.matches(in: raw, range: NSRange(location: 0, length: ns.length))
            guard let last = matches.last else { continue }
            let text = ns.substring(from: last.range.location + last.range.length)
                .trimmingCharacters(in: .whitespaces)
            if text.isEmpty { continue }
            for m in matches {
                let min = Double(ns.substring(with: m.range(at: 1))) ?? 0
                let sec = Double(ns.substring(with: m.range(at: 2))) ?? 0
                out.append((time: min * 60 + sec, text: text))
            }
        }
        return out.sorted { $0.time < $1.time }
    }
    func musicControl(_ action: String) {
        // action 只来自固定按钮：previous / playpause / next
        let cmd: String
        switch action {
        case "previous": cmd = "previous track"
        case "next": cmd = "next track"
        default: cmd = "playpause"
        }
        musicQueue.async { [weak self] in
            _ = self?.runAppleScript("tell application \"Music\" to \(cmd)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self?.pollMusic() }
        }
    }
    func seekMusic(fraction: Double) {
        guard musicDuration > 0 else { return }
        let target = max(0, min(musicDuration, musicDuration * fraction))
        musicPosition = target
        updateLyricLines()
        musicQueue.async { [weak self] in
            _ = self?.runAppleScript("tell application \"Music\" to set player position to \(target)")
        }
    }

    // MARK: 自选股票实时动态
    // 腾讯公开接口主源、新浪备源；交易时段每10秒刷新，非交易时段每5分钟核一次显示收盘价；
    // 拉取失败保留上次数据并标注，不空白。两源均为非官方公开接口，字段变动/限流时靠备源兜底。
    func startStockPolling() {
        fetchStock()
        Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            guard let self else { return }
            if Self.isTradingTime() { self.fetchStock() }
            else if let last = self.stockLastFetch, Date().timeIntervalSince(last) >= 300 { self.fetchStock() }
            else if self.stockLastFetch == nil { self.fetchStock() }
        }
    }
    static func isTradingTime(_ date: Date = Date()) -> Bool {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let weekday = cal.component(.weekday, from: date) // 1=周日 7=周六
        guard (2...6).contains(weekday) else { return false }
        let mins = cal.component(.hour, from: date) * 60 + cal.component(.minute, from: date)
        return (570...690).contains(mins) || (780...900).contains(mins) // 9:30-11:30 / 13:00-15:00
    }
    private func applyStock(name: String, price: Double, prevClose: Double,
                            pct: Double?, quoteTime: String) {
        stockName = name.isEmpty ? stockName : name
        stockPrice = price
        stockChangeAmt = price - prevClose
        stockChangePct = pct ?? (prevClose > 0 ? (price - prevClose) / prevClose * 100 : nil)
        stockQuoteTime = quoteTime
        stockLastFetch = Date()
        stockStatus = Self.isTradingTime() ? "实时" : "已收盘"
        NSLog("My desk 股票 %@ %@ %.2f %@%% %@", stockName, stockCode, price,
              stockChangePct.map { String(format: "%.2f", $0) } ?? "-", quoteTime)
    }
    private func stockFailed() {
        stockInFlight = false
        stockLastFetch = Date() // 非交易时段失败后5分钟再试，交易时段仍每10秒
        // 保留上次数据；从未成功才显示暂不可用，下个周期自动重试
        stockStatus = stockPrice == nil ? "行情暂不可用" : "暂时未更新"
        NSLog("My desk 股票行情拉取失败，保留上次数据")
    }
    var stockSymbol: String {
        let raw = (config.stockSymbol ?? "sz000001").lowercased()
        return raw.range(of: "^(sh|sz|bj)[0-9]{6}$", options: .regularExpression) != nil ? raw : "sz000001"
    }
    func fetchStock() {
        guard !stockInFlight else { return }
        stockInFlight = true
        stockCode = String(stockSymbol.dropFirst(2))
        // 主源：腾讯 qt.gtimg.cn（GBK，~分隔：1名称 3现价 4昨收 30时间 31涨跌额 32涨跌幅%）
        guard let url = URL(string: "https://qt.gtimg.cn/q=\(stockSymbol)") else { stockFailed(); return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                if let data,
                   let text = Self.decodeGB18030(data),
                   let quoted = text.split(separator: "\"").dropFirst().first {
                    let f = quoted.split(separator: "~", omittingEmptySubsequences: false).map(String.init)
                    if f.count > 32, let price = Double(f[3]), let prev = Double(f[4]), price > 0 {
                        self.stockInFlight = false
                        self.applyStock(name: f[1], price: price, prevClose: prev,
                                        pct: Double(f[32]), quoteTime: Self.formatQuoteTime(f[30]))
                        return
                    }
                }
                self.fetchStockSina() // 主源失败切备源
            }
        }.resume()
    }
    private func fetchStockSina() {
        // 备源：新浪 hq.sinajs.cn（GBK，逗号分隔：0名称 2昨收 3现价 30日期 31时间；须带Referer）
        guard let url = URL(string: "https://hq.sinajs.cn/list=\(stockSymbol)") else { stockFailed(); return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        req.setValue("https://finance.sina.com.cn", forHTTPHeaderField: "Referer")
        req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.stockInFlight = false
                if let data,
                   let text = Self.decodeGB18030(data),
                   let quoted = text.split(separator: "\"").dropFirst().first {
                    let f = quoted.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
                    if f.count > 31, let price = Double(f[3]), let prev = Double(f[2]), price > 0 {
                        self.applyStock(name: f[0], price: price, prevClose: prev, pct: nil,
                                        quoteTime: "\(f[30]) \(f[31])")
                        return
                    }
                }
                self.stockFailed()
            }
        }.resume()
    }
    static func decodeGB18030(_ data: Data) -> String? {
        let enc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        return String(data: data, encoding: enc)
    }
    static func formatQuoteTime(_ raw: String) -> String {
        // 腾讯时间形如 20261230150000 -> 2026-12-30 15:00:00
        let digits = raw.filter { $0.isNumber }
        guard digits.count >= 14 else { return raw }
        let d = Array(digits)
        return "\(String(d[0..<4]))-\(String(d[4..<6]))-\(String(d[6..<8])) \(String(d[8..<10])):\(String(d[10..<12])):\(String(d[12..<14]))"
    }

    // 配置
    private var configURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MyDesk", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("config.json")
    }
    func loadConfig() {
        if let data = try? Data(contentsOf: configURL),
           let cfg = try? JSONDecoder().decode(AppConfig.self, from: data) {
            config = cfg
        }
        for id in CardID.allCases where config.cards[id.rawValue] == nil {
            config.cards[id.rawValue] = CardConfig()
        }
    }
    func saveConfig() {
        if let data = try? JSONEncoder().encode(config) {
            try? data.write(to: configURL)
        }
        objectWillChange.send()
    }
    func card(_ id: CardID) -> CardConfig { config.cards[id.rawValue] ?? CardConfig() }
    func setCard(_ id: CardID, _ mutate: (inout CardConfig) -> Void) {
        var c = card(id); mutate(&c)
        config.cards[id.rawValue] = c
        saveConfig()
    }
}

// MARK: - 美化样式
struct CardTitle: View {
    let text: String
    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(Color(red: 0.45, green: 0.95, blue: 0.88)).frame(width: 7, height: 7)
            Text(text).font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
            Spacer()
        }
    }
}

// MARK: - 卡片视图
struct ClockView: View {
    @ObservedObject var store: DeskStore
    var body: some View {
        let scale = store.config.clockScale
        VStack(spacing: 10) {
            Text(store.now, format: .dateTime.hour().minute())
                .font(.system(size: 150 * scale, weight: .thin, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white)
                .shadow(color: store.config.clockShadow ? .black.opacity(0.55) : .clear,
                        radius: store.config.clockShadow ? 14 : 0, x: 0, y: 4)
            Text(store.now, format: .dateTime.month().day().weekday(.wide))
                .font(.system(size: 30 * scale, weight: .medium))
                .foregroundStyle(.white)
                .shadow(color: store.config.clockShadow ? .black.opacity(0.55) : .clear,
                        radius: store.config.clockShadow ? 8 : 0, x: 0, y: 2)
            Text(store.weatherText)
                .font(.system(size: 22 * scale, weight: .regular))
                .foregroundStyle(.white.opacity(0.92))
                .shadow(color: store.config.clockShadow ? .black.opacity(0.55) : .clear,
                        radius: store.config.clockShadow ? 8 : 0, x: 0, y: 2)
                .padding(.top, 2)
            // 天气下方：磁盘可用容量，只要数字+G、小字、无文字标签
            if !store.diskText.isEmpty {
                Text(store.diskText)
                    .font(.system(size: 15 * scale, weight: .regular, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.85))
                    .shadow(color: store.config.clockShadow ? .black.opacity(0.55) : .clear,
                            radius: store.config.clockShadow ? 8 : 0, x: 0, y: 2)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(18)
        // 中间大时钟不要底板，只留白字阴影
    }
}

struct EventsView: View {
    @ObservedObject var store: DeskStore
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            CardTitle(text: "未来7天")
            if store.events.isEmpty {
                Text("近期无安排").foregroundStyle(Color.white.opacity(0.88)).font(.system(size: 15))
                Spacer()
            } else {
                ForEach(store.events, id: \.eventIdentifier) { e in
                    HStack(alignment: .top, spacing: 10) {
                        VStack(spacing: 0) {
                            Text(e.startDate, format: .dateTime.day())
                                .font(.system(size: 20, weight: .semibold, design: .rounded))
                                .foregroundStyle(.white)
                            Text(e.startDate, format: .dateTime.month(.abbreviated))
                                .font(.system(size: 10)).foregroundStyle(Color.white.opacity(0.88))
                        }.frame(width: 36)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(e.title ?? "（无标题）").font(.system(size: 15, weight: .medium)).foregroundStyle(.white).lineLimit(1)
                            Text(e.isAllDay ? "全天" : e.startDate.formatted(date: .omitted, time: .shortened))
                                .font(.system(size: 12)).foregroundStyle(Color.white.opacity(0.88))
                        }
                        Spacer()
                    }
                }
                Spacer(minLength: 0)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .shadow(color: .black.opacity(0.60), radius: 6, x: 0, y: 2)
        // 右侧卡片也去底板，只留白字阴影
    }
}

struct RemindersView: View {
    @ObservedObject var store: DeskStore
    var onAdd: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            CardTitle(text: "提醒事项")
            if store.reminders.isEmpty {
                Text("暂无提醒").foregroundStyle(Color.white.opacity(0.88)).font(.system(size: 15))
            } else {
                ForEach(store.reminders, id: \.calendarItemIdentifier) { r in
                    HStack(spacing: 10) {
                        Button { store.completeReminder(r) } label: {
                            Image(systemName: "circle").font(.system(size: 17))
                                .foregroundStyle(Color(red: 0.35, green: 0.90, blue: 0.82))
                                .frame(width: 32, height: 32)
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        Text(r.title ?? "").font(.system(size: 15)).foregroundStyle(.white).lineLimit(1)
                        Spacer()
                    }
                }
            }
            Spacer(minLength: 0)
            Button(action: onAdd) {
                Label("新增提醒", systemImage: "plus.circle.fill")
                    .font(.system(size: 14, weight: .medium))
                    .frame(minHeight: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color(red: 0.35, green: 0.90, blue: 0.82))
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .shadow(color: .black.opacity(0.60), radius: 6, x: 0, y: 2)
        // 右侧卡片也去底板，只留白字阴影
    }
}

struct MonthCalendarView: View {
    @ObservedObject var store: DeskStore

    private var cal: Calendar { Calendar.current }
    private var displayedMonth: Date {
        let base = cal.date(from: cal.dateComponents([.year, .month], from: store.now))!
        return cal.date(byAdding: .month, value: store.calendarMonthOffset, to: base)!
    }
    private func date(day: Int) -> Date {
        cal.date(byAdding: .day, value: day - 1, to: displayedMonth)!
    }
    // 有事件的日期集合（含跨天事件覆盖的每一天）
    private var eventDays: Set<Int> {
        var days = Set<Int>()
        let range = cal.range(of: .day, in: .month, for: displayedMonth)!
        for e in store.monthEvents {
            let s = max(e.startDate, displayedMonth)
            let endExcl = cal.date(byAdding: .month, value: 1, to: displayedMonth)!
            // 全天事件 endDate 为次日0点，减1秒取最后一天
            let last = min(e.endDate.addingTimeInterval(-1), endExcl.addingTimeInterval(-1))
            guard last >= s else { continue }
            var d = cal.component(.day, from: s)
            let lastDay = cal.component(.day, from: last)
            while d <= lastDay && range.contains(d) { days.insert(d); d += 1 }
        }
        return days
    }
    private func events(on day: Int) -> [EKEvent] {
        let dayStart = date(day: day)
        let dayEnd = cal.date(byAdding: .day, value: 1, to: dayStart)!
        return store.monthEvents.filter { $0.startDate < dayEnd && $0.endDate > dayStart }
    }

    var body: some View {
        let month = displayedMonth
        let range = cal.range(of: .day, in: .month, for: month)!
        let lead = (cal.component(.weekday, from: month) + 5) % 7  // 周一起
        let isCurrentMonth = store.calendarMonthOffset == 0
        let today = cal.component(.day, from: store.now)
        let selected = store.calendarSelectedDay ?? (isCurrentMonth ? today : 1)
        let marked = eventDays
        let dayEvents = events(on: selected)
        VStack(alignment: .leading, spacing: 8) {
            // 标题 + 翻月箭头
            HStack(spacing: 8) {
                Circle().fill(Color(red: 0.45, green: 0.95, blue: 0.88)).frame(width: 7, height: 7)
                Text(month.formatted(.dateTime.year().month(.wide)))
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                Spacer()
                if !isCurrentMonth {
                    Button("今天") { store.calendarMonthOffset = 0; store.calendarSelectedDay = nil }
                        .buttonStyle(.plain)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color(red: 0.35, green: 0.90, blue: 0.82))
                }
                Button { store.calendarMonthOffset -= 1; store.calendarSelectedDay = nil } label: {
                    Image(systemName: "chevron.left").font(.system(size: 15, weight: .bold))
                        .frame(width: 38, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(.white)
                .help("上一个月")
                Button { store.calendarMonthOffset += 1; store.calendarSelectedDay = nil } label: {
                    Image(systemName: "chevron.right").font(.system(size: 15, weight: .bold))
                        .frame(width: 38, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(.white)
                .help("下一个月")
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 7), spacing: 4) {
                ForEach(["一","二","三","四","五","六","日"], id: \.self) {
                    Text($0).font(.system(size: 11, weight: .semibold)).foregroundStyle(Color.white.opacity(0.88))
                        .frame(height: 16)
                }
                ForEach(0..<lead, id: \.self) { _ in Text("").frame(height: 36) }
                ForEach(range, id: \.self) { d in
                    let isToday = isCurrentMonth && d == today
                    let isSelected = d == selected
                    Button { store.calendarSelectedDay = d } label: {
                        VStack(spacing: 1) {
                            Text("\(d)")
                                .font(.system(size: 14, weight: isToday ? .bold : .regular, design: .rounded))
                                .frame(width: 28, height: 28)
                                .background(isToday ? Color(red: 0.10, green: 0.55, blue: 0.50)
                                            : (isSelected ? Color.white.opacity(0.28) : .clear))
                                .foregroundStyle(.white)
                                .clipShape(Circle())
                                .overlay(Circle().stroke(isSelected && !isToday ? Color.white.opacity(0.9) : .clear, lineWidth: 1.2))
                            Circle()
                                .fill(marked.contains(d) ? Color(red: 0.35, green: 0.90, blue: 0.82) : .clear)
                                .frame(width: 4, height: 4)
                        }
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            // 选中日期的事件
            VStack(alignment: .leading, spacing: 5) {
                Text("\(cal.component(.month, from: month))月\(selected)日" + (dayEvents.isEmpty ? "" : " · \(dayEvents.count)条"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.92))
                if dayEvents.isEmpty {
                    Text("当日无事件").font(.system(size: 13)).foregroundStyle(Color.white.opacity(0.75))
                } else {
                    ForEach(Array(dayEvents.prefix(3)), id: \.eventIdentifier) { e in
                        HStack(alignment: .top, spacing: 7) {
                            Circle().fill(Color(cgColor: e.calendar.cgColor))
                                .frame(width: 7, height: 7).padding(.top, 5)
                            Text(e.isAllDay ? "全天" : e.startDate.formatted(date: .omitted, time: .shortened))
                                .font(.system(size: 12)).foregroundStyle(Color.white.opacity(0.85))
                                .frame(width: 42, alignment: .leading)
                            Text(e.title ?? "（无标题）")
                                .font(.system(size: 13, weight: .medium)).foregroundStyle(.white)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                    }
                    if dayEvents.count > 3 {
                        Text("还有\(dayEvents.count - 3)条…")
                            .font(.system(size: 12)).foregroundStyle(Color.white.opacity(0.75))
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .shadow(color: .black.opacity(0.60), radius: 6, x: 0, y: 2)
        // 无底板白字；加翻月箭头+事件标记/列表
        .onAppear { store.loadMonthEvents(monthStart: displayedMonth) }
        .onChange(of: store.calendarMonthOffset) { _, _ in store.loadMonthEvents(monthStart: displayedMonth) }
    }
}


struct MusicView: View {
    @ObservedObject var store: DeskStore
    private func fmt(_ sec: Double) -> String {
        let s = max(0, Int(sec.rounded()))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
    var body: some View {
        let playing = store.musicState == "playing"
        let hasTrack = !store.musicTitle.isEmpty
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                if let art = store.musicArtwork {
                    Image(nsImage: art)
                        .resizable().aspectRatio(contentMode: .fill)
                        .frame(width: 72, height: 72)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                } else {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(Color.white.opacity(0.15))
                        .frame(width: 72, height: 72)
                        .overlay(Image(systemName: "music.note")
                            .font(.system(size: 28)).foregroundStyle(Color.white.opacity(0.85)))
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(playing ? "正在播放" : (hasTrack ? "已暂停" : "Apple Music"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.75))
                    Text(hasTrack ? store.musicTitle : "未在播放")
                        .font(.system(size: 20, weight: .semibold)).foregroundStyle(.white)
                        .lineLimit(1).minimumScaleFactor(0.75)
                    Text(hasTrack ? "\(store.musicArtist) · Apple Music" : "打开音乐开始播放")
                        .font(.system(size: 13)).foregroundStyle(Color.white.opacity(0.85))
                        .lineLimit(1).minimumScaleFactor(0.8)
                }
                Spacer(minLength: 0)
            }
            // 实时歌词两行：当前句亮、下一句淡
            VStack(alignment: .leading, spacing: 4) {
                Text(store.lyricCurrent.isEmpty ? " " : store.lyricCurrent)
                    .font(.system(size: 17, weight: .medium)).foregroundStyle(.white)
                    .lineLimit(1).minimumScaleFactor(0.7)
                Text(store.lyricNext.isEmpty ? " " : store.lyricNext)
                    .font(.system(size: 14)).foregroundStyle(Color.white.opacity(0.55))
                    .lineLimit(1).minimumScaleFactor(0.7)
            }
            .frame(height: 44, alignment: .topLeading)
            HStack(spacing: 30) {
                Spacer()
                Button { store.musicControl("previous") } label: {
                    Image(systemName: "backward.fill").font(.system(size: 20))
                        .frame(width: 40, height: 40).contentShape(Rectangle())
                }.buttonStyle(.plain).foregroundStyle(.white)
                Button { store.musicControl("playpause") } label: {
                    Image(systemName: playing ? "pause.fill" : "play.fill")
                        .font(.system(size: 18, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(Circle().fill(Color(red: 0.98, green: 0.18, blue: 0.28)))
                        .contentShape(Circle())
                }.buttonStyle(.plain)
                Button { store.musicControl("next") } label: {
                    Image(systemName: "forward.fill").font(.system(size: 20))
                        .frame(width: 40, height: 40).contentShape(Rectangle())
                }.buttonStyle(.plain).foregroundStyle(.white)
                Spacer()
            }
            VStack(spacing: 4) {
                GeometryReader { geo in
                    let frac = store.musicDuration > 0
                        ? min(1, max(0, store.musicPosition / store.musicDuration)) : 0
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.35)).frame(height: 5)
                        Capsule().fill(Color(red: 0.98, green: 0.18, blue: 0.28))
                            .frame(width: geo.size.width * frac, height: 5)
                    }
                    .frame(height: 16)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).onEnded { v in
                        store.seekMusic(fraction: Double(v.location.x / max(1, geo.size.width)))
                    })
                }.frame(height: 16)
                HStack {
                    Text(fmt(store.musicPosition))
                    Spacer()
                    Text("-" + fmt(store.musicDuration - store.musicPosition))
                }
                .font(.system(size: 11, design: .rounded)).monospacedDigit()
                .foregroundStyle(Color.white.opacity(0.8))
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .shadow(color: .black.opacity(0.60), radius: 6, x: 0, y: 2)
        // 无底板全透明，只留封面白字阴影
    }
}

struct StockView: View {
    @ObservedObject var store: DeskStore
    var body: some View {
        let pct = store.stockChangePct
        let color: Color = pct == nil || pct == 0 ? .white
            : (pct! > 0 ? Color(red: 1.0, green: 0.32, blue: 0.30)
                        : Color(red: 0.25, green: 0.92, blue: 0.45)) // 红涨绿跌
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle().fill(color).frame(width: 7, height: 7)
                Text("自选股票").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                Spacer()
                Text(store.stockQuoteTime.isEmpty ? store.stockStatus
                     : "\(store.stockStatus) · \(store.stockQuoteTime)")
                    .font(.system(size: 11)).foregroundStyle(Color.white.opacity(0.80))
                    .lineLimit(1)
            }
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(store.stockName)
                        .font(.system(size: 20, weight: .semibold)).foregroundStyle(.white).lineLimit(1)
                    Text(store.stockCode)
                        .font(.system(size: 12, design: .rounded)).monospacedDigit()
                        .foregroundStyle(Color.white.opacity(0.80))
                }
                Spacer(minLength: 0)
                if let price = store.stockPrice {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(String(format: "%.2f", price))
                            .font(.system(size: 26, weight: .bold, design: .rounded)).monospacedDigit()
                            .foregroundStyle(color)
                        if let pct {
                            Text(String(format: "%@ %.2f%%", pct > 0 ? "▲" : (pct < 0 ? "▼" : "—"), abs(pct)))
                                .font(.system(size: 15, weight: .semibold, design: .rounded)).monospacedDigit()
                                .foregroundStyle(color)
                        }
                    }
                } else {
                    Text(store.stockStatus)
                        .font(.system(size: 15)).foregroundStyle(Color.white.opacity(0.88))
                }
            }
            Spacer(minLength: 0)
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .shadow(color: .black.opacity(0.60), radius: 6, x: 0, y: 2)
        // 无底板全透明，右侧下方，实时现价涨跌幅
    }
}

// 卡片外壳：锁定角标（随锁定状态实时显隐）
struct CardShellView: View {
    @ObservedObject var store: DeskStore
    let id: CardID
    let content: AnyView
    var body: some View {
        ZStack(alignment: .topTrailing) {
            content
            if store.card(id).locked {
                Image(systemName: "lock.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.60), radius: 4, x: 0, y: 1)
                    .padding(10)
                    // 锁角标在右上角，正压翻月右箭头，必须不吃点击
                    .allowsHitTesting(false)
            }
        }
        // 无底板透明窗口：给整卡一个几乎不可见的命中层，
        // 否则空白处点击穿透到桌面，拖不动卡；按钮仍优先响应
        .background(Color.white.opacity(0.001))
        .contentShape(Rectangle())
    }
}

// MARK: - 卡片窗口（所有版块可拖动 / 锁定 / 右键菜单）
// 拖动在内容层处理：SwiftUI 视图会吞掉窗口的 mouseDown，
// 故用 NSHostingView 子类接管——点在按钮上放行给按钮，其余区域 performDrag 拖窗；锁定后不拖。
final class CardHostingView: NSHostingView<AnyView> {
    weak var cardWindow: CardWindow?
    private var downPoint: NSPoint?
    // 桌面层非激活面板：第一下点击就要送达按钮，不能只用来激活窗口
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        // 先交给 SwiftUI，保证按钮（翻月箭头/日期/勾选）能点；移动超阈值才拖窗
        downPoint = event.locationInWindow
        super.mouseDown(with: event)
    }
    override func mouseDragged(with event: NSEvent) {
        guard let win = cardWindow, let store = win.store,
              !store.card(win.cardID).locked, let down = downPoint else {
            super.mouseDragged(with: event); return
        }
        let p = event.locationInWindow
        guard hypot(p.x - down.x, p.y - down.y) > 6 else { return }
        downPoint = nil
        win.performDrag(with: event) // 阻塞到松开鼠标
        store.setCard(win.cardID) {
            $0.x = Double(win.frame.origin.x); $0.y = Double(win.frame.origin.y); $0.placed = true
        }
    }
    override func mouseUp(with event: NSEvent) {
        downPoint = nil
        super.mouseUp(with: event)
    }
}

final class CardWindow: NSPanel {
    let cardID: CardID
    weak var store: DeskStore?
    var onChanged: (() -> Void)?
    var onResetPosition: (() -> Void)?

    init(id: CardID, store: DeskStore, rootView: AnyView) {
        self.cardID = id
        self.store = store
        super.init(contentRect: NSRect(origin: .zero, size: id.size),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        let host = CardHostingView(rootView: rootView)
        host.frame = NSRect(origin: .zero, size: id.size)
        contentView = host
        host.cardWindow = self
    }
    override var canBecomeKey: Bool { true }

    override func rightMouseDown(with event: NSEvent) {
        guard let store else { return }
        let menu = NSMenu()
        let locked = store.card(cardID).locked
        let lockItem = NSMenuItem(title: locked ? "解锁位置" : "锁定位置",
                                  action: #selector(toggleLock), keyEquivalent: "")
        lockItem.target = self; menu.addItem(lockItem)
        if cardID == .clock {
            menu.addItem(.separator())
            for (label, scale) in [("时钟 · 小", 0.7), ("时钟 · 中", 1.0), ("时钟 · 大", 1.35), ("时钟 · 特大", 1.7)] {
                let item = NSMenuItem(title: label, action: #selector(setClockScale(_:)), keyEquivalent: "")
                item.target = self; item.representedObject = scale
                item.state = abs(store.config.clockScale - scale) < 0.01 ? .on : .off
                menu.addItem(item)
            }
            let shadow = NSMenuItem(title: "时钟阴影", action: #selector(toggleShadow), keyEquivalent: "")
            shadow.target = self
            shadow.state = store.config.clockShadow ? .on : .off
            menu.addItem(shadow)
        }
        let reset = NSMenuItem(title: "回到默认位置", action: #selector(resetPosition), keyEquivalent: "")
        reset.target = self; menu.addItem(reset)
        menu.addItem(.separator())
        let remove = NSMenuItem(title: "移除「\(cardID.title)」", action: #selector(removeCard), keyEquivalent: "")
        remove.target = self; menu.addItem(remove)
        NSMenu.popUpContextMenu(menu, with: event, for: contentView!)
    }
    @objc func toggleLock() {
        store?.setCard(cardID) { $0.locked.toggle() }
        onChanged?()
    }
    @objc func resetPosition() { onResetPosition?() }
    @objc func removeCard() {
        store?.setCard(cardID) { $0.visible = false }
        onChanged?()
    }
    @objc func setClockScale(_ sender: NSMenuItem) {
        guard let scale = sender.representedObject as? Double else { return }
        store?.config.clockScale = scale
        store?.saveConfig()
        onChanged?()
    }
    @objc func toggleShadow() {
        store?.config.clockShadow.toggle()
        store?.saveConfig()
        onChanged?()
    }
}

// MARK: - 外接硬盘靠左
// macOS新图标默认出现在右侧；本类监听挂载并定期巡检，只把外接卷图标移到左列。
// 桌面散文件一律不动（本 App 不移动用户文件）；已在左边的保留原位。
final class LeftDesktopIcons {
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var busy = false

    func start() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self?.arrange() }
            })
        }
        timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in self?.arrange() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.arrange() }
    }

    private func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    func arrange() {
        guard !busy else { return }
        busy = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            defer { DispatchQueue.main.async { self?.busy = false } }
            guard let self else { return }
            // 取桌面全部图标名+位置（外接硬盘也在其中，自动位置为{-1,-1}）
            let query = "tell application \"Finder\" to get {name, desktop position} of every item of desktop"
            var error: NSDictionary?
            guard let result = NSAppleScript(source: query)?.executeAndReturnError(&error),
                  error == nil, result.numberOfItems >= 2 else {
                if let error { NSLog("My desk 靠左巡检失败: %@", "\(error)") }
                return
            }
            let namesDesc = result.atIndex(1)
            let posDesc = result.atIndex(2)
            var items: [(name: String, x: Int, y: Int)] = []
            let count = namesDesc?.numberOfItems ?? 0
            for i in 1...max(count, 1) where i <= count {
                guard let name = namesDesc?.atIndex(i)?.stringValue else { continue }
                let pos = posDesc?.atIndex(i)
                let x = Int(pos?.atIndex(1)?.int32Value ?? -1)
                let y = Int(pos?.atIndex(2)?.int32Value ?? -1)
                items.append((name, x, y))
            }
            // 只排外接卷：/Volumes下除系统卷外的挂载名（与Finder桌面图标名一致）
            var volumeNames = Set((try? FileManager.default.contentsOfDirectory(atPath: "/Volumes")) ?? [])
            volumeNames.subtract(["Macintosh HD", "Recovery"])
            if let rootName = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeNameKey]).volumeName {
                volumeNames.remove(rootName)
            }
            let volumeItems = items.filter { volumeNames.contains($0.name) }
            guard !volumeItems.isEmpty else { return }
            let screenH = Int(NSScreen.main?.frame.height ?? 1692)
            // 左列槽位：x=70起每列+120，y=90起每行+120，到底换列
            func slot(_ idx: Int) -> (Int, Int) {
                let rows = max(1, (screenH - 90 - 160) / 120 + 1)
                return (70 + (idx / rows) * 120, 90 + (idx % rows) * 120)
            }
            // 已在左边的图标占住的槽位
            var occupied = Set<String>()
            for it in volumeItems where it.x >= 0 && it.x < 400 {
                occupied.insert("\((it.x - 70 + 60) / 120),\((it.y - 90 + 60) / 120)")
            }
            var next = 0
            for it in volumeItems {
                if it.x >= 0 && it.x < 400 { continue } // 已在左边，不动
                while occupied.contains("\(next / max(1, (screenH - 90 - 160) / 120 + 1)),\(next % max(1, (screenH - 90 - 160) / 120 + 1))") { next += 1 }
                let (x, y) = slot(next)
                occupied.insert("\(next / max(1, (screenH - 90 - 160) / 120 + 1)),\(next % max(1, (screenH - 90 - 160) / 120 + 1))")
                next += 1
                let script = "tell application \"Finder\" to set desktop position of item \"\(self.escape(it.name))\" of desktop to {\(x), \(y)}"
                var err: NSDictionary?
                NSAppleScript(source: script)?.executeAndReturnError(&err)
                if let err { NSLog("My desk 图标靠左失败 %@: %@", it.name, "\(err)") }
                else { NSLog("My desk 图标靠左 %@ -> {%d, %d}", it.name, x, y) }
            }
        }
    }
}

// MARK: - App 主体
final class AppDelegate: NSObject, NSApplicationDelegate {
    let store = DeskStore()
    let leftIcons = LeftDesktopIcons()
    var statusItem: NSStatusItem!
    var windows: [CardID: CardWindow] = [:]

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        // 菜单栏图标：优先用 assets 提供的 menubar@2x.png（模板图），缺失时用系统符号
        if let url = Bundle.main.url(forResource: "menubar@2x", withExtension: "png"),
           let icon = NSImage(contentsOf: url) {
            icon.size = NSSize(width: 31, height: 22)
            icon.isTemplate = true // 模板图：浅色栏黑线、深色栏自动变白
            statusItem.button?.image = icon
        } else {
            statusItem.button?.image = NSImage(systemSymbolName: "rectangle.on.rectangle.angled",
                                               accessibilityDescription: "My desk")
        }
        statusItem.button?.title = ""
        buildWindows()
        rebuildMenu()
        store.start()
        // 自动归档已取消：强制关并落盘，永不启动archiver
        leftIcons.start() // 仅外接硬盘靠左；桌面散文件不移动
    }

    func buildWindows() {
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 3008, height: 1692)
        var nextY = screen.maxY - 24
        for id in CardID.allCases {
            let view: AnyView
            switch id {
            case .clock: view = AnyView(ClockView(store: store))
            case .events: view = AnyView(EventsView(store: store))
            case .reminders: view = AnyView(RemindersView(store: store, onAdd: { [weak self] in self?.promptAddReminder() }))
            case .calendar: view = AnyView(MonthCalendarView(store: store))
            case .music: view = AnyView(MusicView(store: store))
            case .stock: view = AnyView(StockView(store: store))
            }
            let lockedBadge = AnyView(CardShellView(store: store, id: id, content: view))
            let win = CardWindow(id: id, store: store, rootView: AnyView(lockedBadge.environment(\.colorScheme, .light)))
            win.onChanged = { [weak self] in if let w = self?.windows[.clock] { self?.resizeClockWindow(w, centered: false) }; self?.applyVisibility(); self?.rebuildMenu() }
            win.onResetPosition = { [weak self] in self?.resetPosition(id) }
            var cfg = store.card(id)
            if id == .calendar && store.config.calendarHeightV2 != true {
                // 月历加高280→430：顶边不动、向下生长，避免压住上方提醒卡
                if cfg.placed {
                    store.setCard(id) { $0.y -= 150 }
                    cfg = store.card(id)
                }
                store.config.calendarHeightV2 = true
                store.saveConfig()
            }
            if id == .clock { resizeClockWindow(win, centered: !cfg.placed) }
            if cfg.placed {
                win.setFrameOrigin(clampedOrigin(NSPoint(x: cfg.x, y: cfg.y), size: win.frame.size, screen: screen))
            } else if id == .clock {
                // 桌面中间大时钟：略高于正中
                win.setFrameOrigin(NSPoint(x: screen.midX - win.frame.width / 2,
                                           y: screen.midY - win.frame.height / 2 + screen.height * 0.14))
                store.setCard(id) { $0.x = Double(win.frame.origin.x); $0.y = Double(win.frame.origin.y); $0.placed = true }
            } else if id == .music {
                // 首次出现：放在月历正下方
                let calFrame = windows[.calendar]?.frame
                let y = (calFrame?.minY ?? (screen.minY + id.size.height + 60)) - 18 - id.size.height
                win.setFrameOrigin(clampedOrigin(NSPoint(x: screen.maxX - id.size.width - 24, y: y),
                                                 size: win.frame.size, screen: screen))
                store.setCard(id) { $0.x = Double(win.frame.origin.x); $0.y = Double(win.frame.origin.y); $0.placed = true }
            } else if id == .stock {
                // 首次出现：放在音乐卡正下方
                let musicFrame = windows[.music]?.frame
                let y = (musicFrame?.minY ?? (screen.minY + id.size.height + 60)) - 18 - id.size.height
                win.setFrameOrigin(clampedOrigin(NSPoint(x: screen.maxX - id.size.width - 24, y: y),
                                                 size: win.frame.size, screen: screen))
                store.setCard(id) { $0.x = Double(win.frame.origin.x); $0.y = Double(win.frame.origin.y); $0.placed = true }
            } else {
                nextY -= id.size.height
                win.setFrameOrigin(NSPoint(x: screen.maxX - id.size.width - 24, y: nextY))
                nextY -= 18
                store.setCard(id) { $0.x = Double(win.frame.origin.x); $0.y = Double(win.frame.origin.y); $0.placed = true }
            }
            windows[id] = win
        }
        applyVisibility()
    }

    func resizeClockWindow(_ win: CardWindow, centered: Bool) {
        let scale = store.config.clockScale
        let size = NSSize(width: CardID.clock.size.width * scale,
                          height: CardID.clock.size.height * scale)
        var frame = win.frame
        let center = NSPoint(x: frame.midX, y: frame.midY)
        frame.size = size
        if centered || frame.origin == .zero {
            if let screen = NSScreen.main?.visibleFrame {
                frame.origin = NSPoint(x: screen.midX - size.width / 2,
                                       y: screen.midY - size.height / 2 + screen.height * 0.14)
            }
        } else {
            frame.origin = NSPoint(x: center.x - size.width / 2, y: center.y - size.height / 2)
        }
        win.setFrame(frame, display: true)
        win.contentView?.frame = NSRect(origin: .zero, size: size)
        store.setCard(.clock) { $0.x = Double(frame.origin.x); $0.y = Double(frame.origin.y); $0.placed = true }
    }

    // 默认布局：时钟略高于正中、文件夹在时钟上方，事件/提醒/月历右侧纵排
    func defaultOrigin(_ id: CardID, screen: NSRect) -> NSPoint {
        if id == .clock {
            let w = CardID.clock.size.width * store.config.clockScale
            let h = CardID.clock.size.height * store.config.clockScale
            return NSPoint(x: screen.midX - w / 2, y: screen.midY - h / 2 + screen.height * 0.14)
        }
        var y = screen.maxY - 24
        for other in [CardID.events, .reminders, .calendar, .music, .stock] {
            y -= other.size.height
            if other == id { return NSPoint(x: screen.maxX - id.size.width - 24, y: y) }
            y -= 18
        }
        return NSPoint(x: screen.maxX - id.size.width - 24, y: y)
    }
    func clampedOrigin(_ origin: NSPoint, size: NSSize, screen: NSRect) -> NSPoint {
        NSPoint(x: min(max(origin.x, screen.minX), max(screen.minX, screen.maxX - size.width)),
                y: min(max(origin.y, screen.minY), max(screen.minY, screen.maxY - size.height)))
    }
    func resetPosition(_ id: CardID) {
        guard let win = windows[id], let screen = NSScreen.main?.visibleFrame else { return }
        if id == .clock { resizeClockWindow(win, centered: true) }
        let origin = defaultOrigin(id, screen: screen)
        win.setFrameOrigin(origin)
        store.setCard(id) { $0.x = Double(origin.x); $0.y = Double(origin.y); $0.placed = true; $0.visible = true }
        applyVisibility(); rebuildMenu()
    }
    @objc func resetLayout() {
        // 一键恢复默认布局：全部显示、解锁、回默认位置
        for id in CardID.allCases {
            store.setCard(id) { $0.visible = true; $0.locked = false }
            resetPosition(id)
        }
        applyVisibility(); rebuildMenu()
    }
    @objc func lockAll() {
        for id in CardID.allCases { store.setCard(id) { $0.locked = true } }
        rebuildMenu()
    }
    @objc func unlockAll() {
        for id in CardID.allCases { store.setCard(id) { $0.locked = false } }
        rebuildMenu()
    }

    func applyVisibility() {
        for (id, win) in windows {
            if store.card(id).visible { win.orderFront(nil) } else { win.orderOut(nil) }
        }
    }

    func rebuildMenu() {
        let menu = NSMenu()
        let header = NSMenuItem(title: "My desk · 勾选要显示的卡片", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())
        for id in CardID.allCases {
            let cfg = store.card(id)
            let item = NSMenuItem(title: id.title + (cfg.locked ? "（已锁定）" : ""),
                                  action: #selector(toggleCard(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = id.rawValue
            item.state = cfg.visible ? .on : .off
            menu.addItem(item)
            let lock = NSMenuItem(title: cfg.locked ? "　解锁位置" : "　锁定位置",
                                  action: #selector(toggleLockMenu(_:)), keyEquivalent: "")
            lock.target = self
            lock.representedObject = id.rawValue
            menu.addItem(lock)
            let reset = NSMenuItem(title: "　回到默认位置", action: #selector(resetPositionMenu(_:)), keyEquivalent: "")
            reset.target = self
            reset.representedObject = id.rawValue
            menu.addItem(reset)
        }
        let lockAllItem = NSMenuItem(title: "全部锁定位置", action: #selector(lockAll), keyEquivalent: "")
        lockAllItem.target = self; menu.addItem(lockAllItem)
        let unlockAllItem = NSMenuItem(title: "全部解锁位置", action: #selector(unlockAll), keyEquivalent: "")
        unlockAllItem.target = self; menu.addItem(unlockAllItem)
        let resetLayoutItem = NSMenuItem(title: "恢复默认布局", action: #selector(resetLayout), keyEquivalent: "")
        resetLayoutItem.target = self; menu.addItem(resetLayoutItem)
        menu.addItem(.separator())
        let clockHeader = NSMenuItem(title: "中间大时钟大小", action: nil, keyEquivalent: "")
        clockHeader.isEnabled = false; menu.addItem(clockHeader)
        for (label, scale) in [("　小", 0.7), ("　中", 1.0), ("　大", 1.35), ("　特大", 1.7)] {
            let item = NSMenuItem(title: label, action: #selector(setClockScaleMenu(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = scale
            item.state = abs(store.config.clockScale - scale) < 0.01 ? .on : .off
            menu.addItem(item)
        }
        let shadowItem = NSMenuItem(title: "时钟阴影", action: #selector(toggleShadowMenu), keyEquivalent: "")
        shadowItem.target = self
        shadowItem.state = store.config.clockShadow ? .on : .off
        menu.addItem(shadowItem)
        let centerItem = NSMenuItem(title: "时钟回到桌面中间", action: #selector(centerClock), keyEquivalent: "")
        centerItem.target = self; menu.addItem(centerItem)
        menu.addItem(.separator())
        let refresh = NSMenuItem(title: "刷新事件与提醒", action: #selector(refreshAll), keyEquivalent: "r")
        refresh.target = self; menu.addItem(refresh)
        let add = NSMenuItem(title: "新增提醒…", action: #selector(promptAddReminder), keyEquivalent: "n")
        add.target = self; menu.addItem(add)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "退出My desk", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu
    }

    @objc func toggleCard(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let id = CardID(rawValue: raw) else { return }
        store.setCard(id) { $0.visible.toggle() }
        applyVisibility(); rebuildMenu()
    }
    @objc func toggleLockMenu(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let id = CardID(rawValue: raw) else { return }
        store.setCard(id) { $0.locked.toggle() }
        rebuildMenu()
    }
    @objc func resetPositionMenu(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let id = CardID(rawValue: raw) else { return }
        resetPosition(id)
    }
    @objc func refreshAll() { store.refresh() }
    @objc func setClockScaleMenu(_ sender: NSMenuItem) {
        guard let scale = sender.representedObject as? Double else { return }
        store.config.clockScale = scale; store.saveConfig()
        if let w = windows[.clock] { resizeClockWindow(w, centered: false) }
        rebuildMenu()
    }
    @objc func toggleShadowMenu() {
        store.config.clockShadow.toggle(); store.saveConfig(); rebuildMenu()
    }
    @objc func centerClock() {
        if let w = windows[.clock] { resizeClockWindow(w, centered: true) }
    }
    @objc func promptAddReminder() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "新增提醒"
        alert.informativeText = "写进系统提醒事项，手机同步可见。"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.placeholderString = "提醒内容"
        alert.accessoryView = field
        alert.addButton(withTitle: "添加")
        alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = field
        if alert.runModal() == .alertFirstButtonReturn {
            let title = field.stringValue.trimmingCharacters(in: .whitespaces)
            if !title.isEmpty { store.addReminder(title) }
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
