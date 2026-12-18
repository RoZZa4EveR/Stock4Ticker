import AppKit
import Combine
import ServiceManagement

// MARK: - StockStore

@MainActor
final class StockStore: ObservableObject {

    // MARK: Published state
    @Published var stocks: [Stock] = []
    @Published var isLoading = false
    @Published var lastUpdated: Date?
    @Published var hasError = false
    @Published var errorMessage: String?

    // Settings
    @Published var symbols: [String] = [] { didSet { saveSettings() } }
    @Published var refreshInterval: TimeInterval = 30 { didSet { saveSettings(); rescheduleRefresh() } }
    @Published var showInMenuBar: MenuBarDisplay = .cycling { didSet { saveSettings() } }
    @Published var cycleInterval: TimeInterval = 3 { didSet { saveSettings() } }

    // Launch at login — backed by SMAppService, not UserDefaults
    @Published var launchAtLogin = false {
        didSet {
            guard !isLoadingSettings, launchAtLogin != oldValue else { return }
            applyLaunchAtLogin(launchAtLogin)
        }
    }

    // MARK: Private
    private let service = TradingViewService.shared
    private var refreshTask: Task<Void, Never>?
    private var wakeTask: Task<Void, Never>?
    private var wakeObserver: NSObjectProtocol?
    /// Nastaví se, když je potřeba nový fetch, ale jiný právě běží (např. přidání
    /// symbolu během refreshe) — fetchStocks() pak po doběhnutí hned načte znovu.
    private var refetchRequested = false
    private var started = false
    private var isLoadingSettings = false
    // Explicitní suite name zajistí persistenci jak při swift run, tak v .app bundlu
    private let ud = UserDefaults(suiteName: "cz.stock4ticker.app") ?? .standard

    // MARK: Init

    init() {
        loadSettings()
        if symbols.isEmpty {
            symbols = ["COINBASE:BTCUSD"]
        }
        // Reflect the actual SMAppService registration, not a stored flag
        isLoadingSettings = true
        launchAtLogin = SMAppService.mainApp.status == .enabled
        isLoadingSettings = false
    }

    private func applyLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            dbg("launchAtLogin -> \(enabled)")
        } catch {
            dbg("launchAtLogin CHYBA: \(error)")
            // Revert the toggle to the real state on failure
            isLoadingSettings = true
            launchAtLogin = SMAppService.mainApp.status == .enabled
            isLoadingSettings = false
        }
    }

    // MARK: Public API

    func startRefreshing() {
        guard !started else { return }
        started = true
        dbg("startRefreshing")
        Task { await fetchStocks() }
        rescheduleRefresh()
        observeWake()
    }

    func refresh() {
        guard !isLoading else { return }
        Task { await fetchStocks() }
    }

    func addSymbol(_ symbol: String) {
        let normalized = service.normalize(symbol.trimmingCharacters(in: .whitespaces))
        guard !normalized.isEmpty, !symbols.contains(normalized) else { return }
        symbols.append(normalized)
        requestFetch()
    }

    func removeSymbol(_ symbol: String) {
        symbols.removeAll { $0 == symbol }
        stocks.removeAll { $0.fullSymbol == symbol || $0.fullSymbol.hasSuffix(":\(symbol)") }
    }

    func moveSymbol(from: IndexSet, to: Int) {
        symbols.move(fromOffsets: from, toOffset: to)
        let ordered = symbols.compactMap { sym in
            stocks.first { $0.fullSymbol == sym || $0.fullSymbol.hasSuffix(":\(sym)") }
        }
        stocks = ordered
    }

    // MARK: Private helpers
    /// Spusť fetch hned, nebo — pokud jeden právě běží — hned po jeho doběhnutí.
    private func requestFetch() {
        if isLoading {
            refetchRequested = true
        } else {
            Task { await fetchStocks() }
        }
    }

    private func fetchStocks() async {
        guard !isLoading else { return }
        guard !symbols.isEmpty else { return }
        isLoading = true
        defer { isLoading = false }
        repeat {
            refetchRequested = false
            await performFetch()
        } while refetchRequested && !symbols.isEmpty
    }

    private func performFetch() async {
        dbg("fetchStocks – symboly: \(symbols)")
        let requested = symbols
        do {
            let fetched = try await service.fetchQuotes(for: requested)
            dbg("OK: \(fetched.map { "\($0.symbol)=\($0.price)" })")
            hasError = false
            errorMessage = nil
            // Prázdná odpověď při neprázdném seznamu = nejspíš rate-limit (scanner
            // vrací HTTP 200 s prázdným polem při příliš častém dotazování, např. 1 s).
            // Nepřepisuj poslední dobrá data prázdnem — symboly by zmizely z lišty.
            if fetched.isEmpty {
                dbg("prázdná odpověď – ponechávám poslední data")
                return
            }
            // Sloučení s předchozími daty: symbol, který v odpovědi chybí (selhal
            // jeho trh, nebo ho scanner nevrátil), si nechá poslední známou hodnotu.
            // Iterujeme přes aktuální `symbols` — mezitím mohl být symbol odebrán.
            stocks = symbols.compactMap { sym in
                fetched.first { Self.matches($0, sym) } ?? stocks.first { Self.matches($0, sym) }
            }
            lastUpdated = Date()
            if let encoded = try? JSONEncoder().encode(stocks) {
                ud.set(encoded, forKey: Keys.cachedQuotes)
            }
        } catch {
            dbg("CHYBA: \(error)")
            hasError = true
            errorMessage = error.localizedDescription
        }
    }

    private static func matches(_ stock: Stock, _ symbol: String) -> Bool {
        stock.fullSymbol == symbol || stock.fullSymbol.hasSuffix(":\(symbol)")
    }

    // Po probuzení z režimu spánku jsou data stará. Chvíli počkej, než se
    // obnoví síť (Wi-Fi se připojuje pár sekund), pak načti a restartuj timer.
    private func observeWake() {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleWake() }
        }
    }

    private func handleWake() {
        dbg("didWake – refresh za 3 s")
        wakeTask?.cancel()
        wakeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, !Task.isCancelled else { return }
            self.requestFetch()
            self.rescheduleRefresh()
        }
    }

    private func rescheduleRefresh() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(refreshInterval))
                guard !Task.isCancelled else { break }
                await fetchStocks()
            }
        }
    }

    // MARK: Persistence

    private enum Keys {
        static let symbols         = "tv_symbols"
        static let refreshInterval = "tv_refreshInterval"
        static let showInMenuBar   = "tv_showInMenuBar"
        static let cycleInterval   = "tv_cycleInterval"
        static let cachedQuotes    = "tv_cachedQuotes"
    }

    private func loadSettings() {
        isLoadingSettings = true
        defer { isLoadingSettings = false }
        if let data = ud.data(forKey: Keys.symbols),
           let decoded = try? JSONDecoder().decode([String].self, from: data) {
            symbols = decoded.map { service.normalize($0) }
        }
        // Poslední známé ceny → lišta naběhne hned, bez čekání na první fetch.
        // Bereme jen hodnoty pro aktuálně uložené symboly a ve správném pořadí.
        if let data = ud.data(forKey: Keys.cachedQuotes),
           let cached = try? JSONDecoder().decode([Stock].self, from: data) {
            stocks = symbols.compactMap { sym in
                cached.first { $0.fullSymbol == sym || $0.fullSymbol.hasSuffix(":\(sym)") }
            }
        }
        // Minimum 5 s — kratší interval (dříve nabízená 1 s) vede k rate-limitu,
        // scanner pak vrací prázdné odpovědi. Starší uloženou 1 s zvedni na 5 s.
        let ri = ud.double(forKey: Keys.refreshInterval)
        refreshInterval = ri >= 5 ? ri : (ri > 0 ? 5 : 30)
        let ci = ud.double(forKey: Keys.cycleInterval)
        cycleInterval = ci > 0 ? ci : 3
        if let raw = ud.string(forKey: Keys.showInMenuBar),
           let val = MenuBarDisplay(rawValue: raw) {
            showInMenuBar = val
        }
    }

    private func saveSettings() {
        guard !isLoadingSettings else { return }
        if let encoded = try? JSONEncoder().encode(symbols) {
            ud.set(encoded, forKey: Keys.symbols)
        }
        ud.set(refreshInterval, forKey: Keys.refreshInterval)
        ud.set(cycleInterval, forKey: Keys.cycleInterval)
        ud.set(showInMenuBar.rawValue, forKey: Keys.showInMenuBar)
    }

    private func dbg(_ msg: @autoclosure () -> String) {
        guard ProcessInfo.processInfo.environment["STOCK4TICKER_DEBUG_LOG"] == "1" else { return }
        let line = "\(Date()): \(msg())\n"
        let url = URL(fileURLWithPath: "/tmp/stock4ticker.log")
        guard let data = line.data(using: .utf8) else { return }
        if FileManager.default.fileExists(atPath: url.path),
           let fh = try? FileHandle(forWritingTo: url) {
            fh.seekToEndOfFile(); fh.write(data); try? fh.close()
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }
}

// MARK: - MenuBarDisplay

enum MenuBarDisplay: String, CaseIterable {
    case cycling = "cycling"
    case all     = "all"
    case stacked = "stacked"

    var label: String {
        switch self {
        case .cycling: return "Cycle"
        case .all:     return "Side by side"
        case .stacked: return "Stacked"
        }
    }
}
