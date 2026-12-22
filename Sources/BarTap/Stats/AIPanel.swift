import AppKit
import BarTapCore

/// Model prices: the table bundled with BarTap, or a newer copy of LiteLLM's public list saved in
/// Application Support. A refresh happens at most once a week (at most daily while a model has no
/// price), only while AI usage is on and the setting allows it. Nothing else is downloaded.
final class AIPrices {
    private(set) var table: [String: ModelPrice] = [:]
    private(set) var fetched = ""
    private var memo: [String: ModelPrice?] = [:]
    private var refreshing = false

    static var savedURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BarTap/ai-prices.json")
    }

    private let bundledURL: URL?

    /// - Parameter bundledURL: the bundled table (tests and the promo exporter pass the repo copy).
    init(bundledURL: URL? = Bundle.main.url(forResource: "ai-prices", withExtension: "json")) {
        self.bundledURL = bundledURL
        load()
    }

    func load() {
        let bundled = bundledURL.flatMap { try? Data(contentsOf: $0) }.flatMap(AIPriceTable.decode)
        let saved = (try? Data(contentsOf: Self.savedURL)).flatMap(AIPriceTable.decode)
        let best = [bundled, saved].compactMap { $0 }.max { $0.fetched < $1.fetched }
        table = best?.models ?? [:]
        fetched = best?.fetched ?? ""
        memo.removeAll()
    }

    func price(_ model: String) -> ModelPrice? {
        if let hit = memo[model] { return hit }
        let p = AIPricing.lookup(model, in: table)
        memo[model] = p
        return p
    }

    func refreshIfNeeded(hasUnpriced: Bool, completion: @escaping () -> Void) {
        let last = UserDefaults.standard.object(forKey: "ai.pricesChecked") as? Date ?? .distantPast
        let age = Date().timeIntervalSince(last)
        guard !refreshing, age > 7 * 86_400 || (hasUnpriced && age > 86_400),
              let url = URL(string: "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json") else { return }
        refreshing = true
        UserDefaults.standard.set(Date(), forKey: "ai.pricesChecked")
        // Ephemeral: no response cache left on disk.
        let session = URLSession(configuration: .ephemeral)
        session.dataTask(with: URLRequest(url: url, timeoutInterval: 30)) { [weak self] data, response, _ in
            defer { session.finishTasksAndInvalidate() }
            let today = AIUsageBook.dayKey(Date(), calendar: Calendar(identifier: .gregorian))
            let compact = data.flatMap { (response as? HTTPURLResponse)?.statusCode == 200 ? AIPriceTable.compact(fromLiteLLM: $0, fetched: today) : nil }
            DispatchQueue.main.async {
                guard let self else { return }
                self.refreshing = false
                guard let compact, let table = AIPriceTable.decode(compact), table.models.count > 50 else { return }
                try? FileManager.default.createDirectory(at: Self.savedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? compact.write(to: Self.savedURL, options: .atomic)
                self.load()
                completion()
            }
        }.resume()
    }
}

/// 2-column grid of per-agent quota cards with rings, threshold colors, and 5h/7d progress bars.
final class AIQuotaCardsView: NSView {
    struct Card: Equatable {
        var name: String
        var primaryPercent: Double?
        var primaryLabel: String
        var primaryDetail: String
        var secondaryLine: String
        var accent: NSColor
    }
    var cards: [Card] = [] { didSet { if cards != oldValue { needsDisplay = true } } }
    static let cardHeight: CGFloat = 68
    static let gap: CGFloat = 8

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let cols = 2
        let w = (bounds.width - Self.gap) / CGFloat(cols)
        for (i, c) in cards.prefix(4).enumerated() {
            let r = NSRect(x: CGFloat(i % cols) * (w + Self.gap),
                           y: CGFloat(i / cols) * (Self.cardHeight + Self.gap),
                           width: w, height: Self.cardHeight)
            let pct = c.primaryPercent
            let color: NSColor = {
                guard let pct else { return c.accent }
                if pct >= 90 { return .systemRed }
                if pct >= 80 { return .systemOrange }
                return c.accent
            }()
            NSColor.labelColor.withAlphaComponent(0.05).setFill()
            NSBezierPath(roundedRect: r, xRadius: 9, yRadius: 9).fill()
            if let pct, pct >= 80 {
                color.withAlphaComponent(0.35).setStroke()
                let border = NSBezierPath(roundedRect: r.insetBy(dx: 0.5, dy: 0.5), xRadius: 9, yRadius: 9)
                border.lineWidth = 1
                border.stroke()
            }
            // Ring + Agent name + big %
            let ringCenter = NSPoint(x: r.minX + 16, y: r.minY + 17)
            let ringR: CGFloat = 6.5
            let track = NSBezierPath()
            track.appendArc(withCenter: ringCenter, radius: ringR, startAngle: 0, endAngle: 360)
            track.lineWidth = 2.1
            color.withAlphaComponent(0.22).setStroke()
            track.stroke()
            if let pct, pct > 0.5 {
                let arc = NSBezierPath()
                arc.appendArc(withCenter: ringCenter, radius: ringR, startAngle: -90,
                              endAngle: -90 + 360 * CGFloat(min(pct / 100, 0.999)), clockwise: false)
                arc.lineWidth = 2.1
                arc.lineCapStyle = .round
                color.setStroke()
                arc.stroke()
            }
            let nameAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11.5, weight: .semibold), .foregroundColor: NSColor.labelColor]
            (c.name as NSString).draw(at: NSPoint(x: r.minX + 27, y: r.minY + 10), withAttributes: nameAttrs)

            let pctStr = pct.map { "\(Int($0.rounded()))%" } ?? "–"
            let pctAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold),
                .foregroundColor: (pct ?? 0) >= 80 ? color : NSColor.labelColor,
            ]
            let ps = (pctStr as NSString).size(withAttributes: pctAttrs)
            (pctStr as NSString).draw(at: NSPoint(x: r.maxX - 9 - ps.width, y: r.minY + 9), withAttributes: pctAttrs)

            // Primary window detail + bar
            let subAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular), .foregroundColor: NSColor.secondaryLabelColor]
            (c.primaryLabel as NSString).draw(at: NSPoint(x: r.minX + 9, y: r.minY + 29), withAttributes: subAttrs)
            let ds = (c.primaryDetail as NSString).size(withAttributes: subAttrs)
            (c.primaryDetail as NSString).draw(at: NSPoint(x: r.maxX - 9 - ds.width, y: r.minY + 29), withAttributes: subAttrs)

            let barRect = NSRect(x: r.minX + 9, y: r.minY + 44, width: r.width - 18, height: 3.5)
            NSColor.labelColor.withAlphaComponent(0.1).setFill()
            NSBezierPath(roundedRect: barRect, xRadius: 1.75, yRadius: 1.75).fill()
            if let pct, pct > 0.5 {
                color.setFill()
                let fw = max(3, barRect.width * CGFloat(min(max(pct / 100, 0), 1)))
                NSBezierPath(roundedRect: NSRect(x: barRect.minX, y: barRect.minY, width: fw, height: barRect.height), xRadius: 1.75, yRadius: 1.75).fill()
            }

            // Secondary window or spend line
            (c.secondaryLine as NSString).draw(in: NSRect(x: r.minX + 9, y: r.minY + 51, width: r.width - 18, height: 13), withAttributes: subAttrs)
        }
    }
}

/// The AI usage dropdown: 2x2 agent quota cards, 30-day sparkline, and ranked top models.
final class AIPanel: StatsPanel {
    override class var width: CGFloat { 392 }
    private let settings: Settings
    private let prices: AIPrices
    private let agents: [AIAgent]
    private var bigField: NSTextField!
    private let rangeControl: NSSegmentedControl
    private let quotaCards = AIQuotaCardsView()
    private let graph = GraphView()
    private let modelsView = RankedBarsView()
    private var lastSnapshot: StatsSnapshot?
    private var lastOptions = StatsRenderer.Options()
    /// The promo exporter pins this to the sample data's day.
    var clock: () -> Date = { Date() }

    private static let quickRanges: [AIRange] = [.today, .week, .month]

    init(settings: Settings, prices: AIPrices, agents: [AIAgent]) {
        self.settings = settings
        self.prices = prices
        self.agents = agents
        self.rangeControl = NSSegmentedControl(labels: [L("Today"), L("This week"), L("This month")], trackingMode: .selectOne, target: nil, action: nil)
        super.init()

        // Header row: AI usage + range switcher + big cost
        let h = NSStackView()
        h.orientation = .horizontal
        h.alignment = .centerY
        let title = NSTextField(labelWithString: L("AI usage"))
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        rangeControl.controlSize = .mini
        rangeControl.selectedSegment = Self.quickRanges.firstIndex(of: settings.aiRange) ?? 0
        rangeControl.target = self
        rangeControl.action = #selector(rangeChanged)
        let big = NSTextField(labelWithString: "–")
        big.font = .monospacedDigitSystemFont(ofSize: 18, weight: .medium)
        big.alignment = .right
        bigField = big
        h.addArrangedSubview(title)
        h.addArrangedSubview(rangeControl)
        h.addArrangedSubview(NSView())
        h.addArrangedSubview(big)
        h.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(h)
        h.widthAnchor.constraint(equalToConstant: Self.width - 28).isActive = true

        // 2x2 Agent Quota Cards
        let rows = max(1, (min(agents.count, 4) + 1) / 2)
        quotaCards.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(quotaCards)
        quotaCards.widthAnchor.constraint(equalToConstant: Self.width - 28).isActive = true
        quotaCards.heightAnchor.constraint(equalToConstant: CGFloat(rows) * AIQuotaCardsView.cardHeight + CGFloat(rows - 1) * AIQuotaCardsView.gap).isActive = true

        // 30-day cost sparkline
        graph.colors = [.systemPurple]
        graph.fixedMax = nil
        graph.minimumPeak = 1
        graph.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(graph)
        graph.widthAnchor.constraint(equalToConstant: Self.width - 28).isActive = true
        graph.heightAnchor.constraint(equalToConstant: 48).isActive = true

        // Top models ranked bars
        section(L("Top models this month"))
        modelsView.maxRows = 4
        modelsView.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(modelsView)
        modelsView.widthAnchor.constraint(equalToConstant: Self.width - 28).isActive = true
        modelsView.heightAnchor.constraint(equalToConstant: RankedBarsView.rowHeight * 4).isActive = true

        finishLayout()
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func rangeChanged() {
        let i = rangeControl.selectedSegment
        guard Self.quickRanges.indices.contains(i) else { return }
        settings.aiRange = Self.quickRanges[i]
        if let s = lastSnapshot { update(s, lastOptions) }
    }

    static func rangeName(_ r: AIRange) -> String {
        switch r {
        case .today: return L("Today")
        case .week: return L("This week")
        case .month: return L("This month")
        case .quarter: return L("This quarter")
        case .year: return L("This year")
        }
    }

    /// "$2,186 / $9,000 · 24%" (used), "$6,814 / $9,000 · 76%" (left), or "limit reached".
    static func creditsText(_ s: AISpend, left: Bool) -> String {
        guard let limit = s.limit, let amount = s.amount(left: left), let fraction = s.fraction(left: left) else {
            return AIFormat.money(s.used, currency: s.currency)
        }
        if s.limitReached { return L("limit reached") + " · " + AIFormat.money(limit, currency: s.currency) }
        return AIFormat.money(amount, currency: s.currency) + " / " + AIFormat.money(limit, currency: s.currency)
            + " · \(Int((fraction * 100).rounded()))%"
    }

    private static var locale: Locale { Loc.isChinese ? Locale(identifier: "zh_CN") : Locale.current }
    private static var timeFormatter: DateFormatter {
        let f = DateFormatter()
        f.locale = locale
        f.dateStyle = .none
        f.timeStyle = .short
        return f
    }

    private func resetShort(_ d: Date?) -> String {
        guard let d else { return "" }
        let sec = Int(d.timeIntervalSince(clock()))
        if sec > 0 && sec < 86_400 {
            let h = sec / 3600, m = (sec % 3600) / 60
            return h > 0 ? "\(h)h\(m)m" : "\(m)m"
        }
        return Self.timeFormatter.string(from: d)
    }

    private static func accent(for agent: AIAgent) -> NSColor {
        switch agent {
        case .claudeCode: return .systemPurple
        case .codex: return .systemTeal
        case .antigravity: return .systemBlue
        case .geminiCLI: return .systemIndigo
        default: return .systemBlue
        }
    }

    override func update(_ s: StatsSnapshot, _ o: StatsRenderer.Options) {
        lastSnapshot = s
        lastOptions = o
        guard let detail = s.aiDetail else { return }
        let cal = Calendar.current, now = clock()
        let chosen = settings.aiAgents
        let activeAgents = AIAgent.allCases.filter { detail.detected.contains($0) && (chosen.isEmpty || chosen.contains($0)) }
        let agentSet = Set(activeAgents)
        let price: (String) -> ModelPrice? = { [prices] in prices.price($0) }
        let range = settings.aiRange
        func from(_ r: AIRange) -> String { AIUsageBook.dayKey(r.start(containing: now, calendar: cal), calendar: cal) }

        let main = detail.book.total(from: from(range), agents: agentSet, prices: price)
        bigField.stringValue = AIFormat.cost(main.cost)
        graph.series = [detail.book.daily(last: 30, now: now, calendar: cal, agents: agentSet, prices: price).map(\.cost)]

        let left = settings.aiPlanLeft
        quotaCards.cards = activeAgents.prefix(4).map { a in
            let plan = detail.plans[a]
            let windows = plan?.current(now: now).sorted(by: { $0.minutes < $1.minutes }) ?? []
            let first = windows.first
            let second = windows.dropFirst().first
            let t = detail.book.total(from: from(range), agents: [a], prices: price)
            let pLabel = first.map { ($0.scope.map { $0 + " " } ?? "") + $0.shortName } ?? "–"
            let pDetail = first.map { w in
                let r = resetShort(w.resetsAt)
                return r.isEmpty ? "\(Int(w.percent(left: left).rounded()))%" : "\(Int(w.percent(left: left).rounded()))% · \(r)"
            } ?? (t.tokens.total > 0 ? AIFormat.tokens(t.tokens.total) : "–")
            let secLine: String
            if let second {
                secLine = "\((second.scope.map { $0 + " " } ?? ""))\(second.shortName)  \(Int(second.percent(left: left).rounded()))%"
            } else if t.tokens.total > 0 {
                secLine = "\(AIFormat.tokens(t.tokens.total)) · \(AIFormat.cost(t.cost))"
            } else {
                secLine = ""
            }
            return AIQuotaCardsView.Card(name: a.planName,
                                         primaryPercent: first?.percent(left: left),
                                         primaryLabel: pLabel,
                                         primaryDetail: pDetail,
                                         secondaryLine: secLine,
                                         accent: Self.accent(for: a))
        }

        let models = detail.book.models(from: from(.month), agents: agentSet, prices: price)
        let topCost = max(models.first?.total.cost ?? 0.01, 0.01)
        let palette: [NSColor] = [.systemPurple, .systemBlue, .systemTeal, .systemIndigo]
        modelsView.items = models.prefix(4).enumerated().map { i, m in
            .init(title: m.model, valueText: AIFormat.cost(m.total.cost),
                  fraction: m.total.cost / topCost, color: palette[i % palette.count])
        }
    }
}
