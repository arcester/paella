import PaellaCore
import Charts
import SwiftUI

struct PaellaApp: App {
    @State private var model = AppModel(dryRun: CommandLine.arguments.contains("--dry-run"))
    @AppStorage(Key.menuBarTemp) private var menuBarIcon = "smoothed"
    @AppStorage(Key.menuBarPower) private var showPower = true
    @AppStorage(Key.menuBarIndicator) private var indicator = "always"
    @AppStorage(Key.menuBarWeight) private var weight = "regular"
    @AppStorage(Key.tempUnit) private var tempUnit = "auto" // re-renders the label when the unit changes

    var body: some Scene {
        MenuBarExtra {
            MenuBarView(model: model)
        } label: {
            // The menu bar shows only the label's first image, so dot, pan and values are drawn into one.
            let text = model.menuLabel.trimmingCharacters(in: .whitespaces)
            let power = showPower ? model.power.map { "\(dec($0)) W" } : nil
            let p = model.pressure
            Image(nsImage: .menuBarLabel(dot: indicator == "always" || (indicator == "alert" && p != .none) ? p.color : nil,
                                         color: indicator == "text" && p != .none ? p.color : .labelColor,
                                         weight: NSFont.Weight(menuBarWeight: weight),
                                         pan: menuBarIcon == "pan", lines: [text.isEmpty ? nil : text, power].compactMap { $0 }))
                .accessibilityLabel([model.pressure.label, text, power ?? ""].filter { !$0.isEmpty }.joined(separator: ", "))
        }
        .menuBarExtraStyle(.window)

        SwiftUI.Settings {
            SettingsView(model: model)
        }
    }
}

extension NSFont.Weight {
    init(menuBarWeight: String) {
        self = switch menuBarWeight {
        case "medium": .medium
        case "semibold": .semibold
        case "bold": .bold
        default: .regular
        }
    }
}

extension AppModel.Pressure {
    var color: NSColor {
        switch self {
        case .none: .systemGreen
        case .limiting: .systemOrange
        case .atLimit: .systemRed
        }
    }

    var label: String {
        switch self {
        case .none: String(localized: "Nada limitado")
        case .limiting: String(localized: "Limitando procesos")
        case .atLimit: String(localized: "Al límite")
        }
    }
}

extension NSImage {
    /// Menu bar label: traffic-light dot, optional pan, then one or two lines of values.
    /// Not a template (the dot keeps its colour), so the rest is drawn in labelColor, resolved at draw time
    /// against the menu bar's own appearance. Lines are laid out on cap height, not line height: digits have
    /// no descenders, so 11.5 pt fits two lines in 22.
    static func menuBarLabel(dot: NSColor?, color: NSColor, weight: NSFont.Weight, pan: Bool, lines: [String]) -> NSImage {
        let base: CGFloat = lines.count > 1 ? 11.5 : 13
        func font(_ size: CGFloat) -> NSFont { .monospacedDigitSystemFont(ofSize: size, weight: weight) }
        func width(_ s: String, _ f: NSFont) -> CGFloat { (s as NSString).size(withAttributes: [.font: f]).width }
        // Width as if each number had a minimum count of integer digits, so "9,8 W" → "10,2 W" or "99 °F" → "100 °F"
        // doesn't resize the status item. °F idles around 100, so it reserves 3 digits; °C and W reserve 2.
        let padded = lines.map { line -> String in // values lead each line
            let digits = line.prefix(while: \.isNumber).count, minDigits = line.contains("°F") ? 3 : 2
            return digits > 0 && digits < minDigits ? String(repeating: "0", count: minDigits - digits) + line : line
        }
        // Lines below the first (power under temperature) shrink until they fit the first line's reserved width,
        // so "12,0 W" never widens the item past "37 °C". Not below 9 pt, to stay legible.
        let fonts = padded.indices.map { i -> NSFont in
            guard i > 0 else { return font(base) }
            let fit = width(padded[0], font(base)), w = width(padded[i], font(base))
            return font(w > fit ? max(9, (base * fit / w * 2).rounded(.down) / 2) : base)
        }
        let textWidth = ceil(zip(padded, fonts).map { width($0, $1) }.max() ?? 0)
        let lineWidths = zip(lines, fonts).map { width($0, $1) }
        let height: CGFloat = 22, gap: CGFloat = 3, dotSize: CGFloat = 7
        let panWidth = pan ? paellaTemplate.size.width : 0
        let panX = dot == nil ? 0 : dotSize + 4, textX = panX + (pan ? panWidth + (lines.isEmpty ? 0 : 4) : 0)
        let block = fonts.map(\.capHeight).reduce(0, +) + gap * CGFloat(max(lines.count - 1, 0))
        return NSImage(size: NSSize(width: textX + textWidth, height: height), flipped: true) { _ in
            if let dot {
                dot.setFill()
                NSBezierPath(ovalIn: NSRect(x: 0, y: (height - dotSize) / 2, width: dotSize, height: dotSize)).fill()
            }
            if pan {
                let r = NSRect(x: panX, y: (height - paellaTemplate.size.height) / 2, width: panWidth, height: paellaTemplate.size.height)
                paellaTemplate.tinted(color).draw(in: r)
            }
            var top = (height - block) / 2
            for ((line, f), w) in zip(zip(lines, fonts), lineWidths) {
                let attrs: [NSAttributedString.Key: Any] = [.font: f, .foregroundColor: color]
                let baseline = top + f.capHeight
                (line as NSString).draw(at: NSPoint(x: textX + textWidth - w, y: baseline - f.ascender), withAttributes: attrs)
                top = baseline + gap
            }
            return true
        }
    }

    /// A template image filled with `color` (its alpha kept).
    func tinted(_ color: NSColor) -> NSImage {
        NSImage(size: size, flipped: false) { [self] rect in
            draw(in: rect)
            color.setFill()
            rect.fill(using: .sourceAtop)
            return true
        }
    }

    /// Monochrome pan for the menu bar: rim, sloped wall, handles; the rice is a lighter fill.
    static let paellaTemplate: NSImage = {
        let img = NSImage(size: NSSize(width: 22, height: 16), flipped: true) { _ in
            NSColor.black.setFill()
            let wall = NSBezierPath(ovalIn: NSRect(x: 5.5, y: 7.5, width: 11, height: 4))
            wall.append(NSBezierPath(rect: NSRect(x: 5.5, y: 7, width: 11, height: 2.5)))
            wall.fill()
            NSBezierPath(ovalIn: NSRect(x: 3, y: 4, width: 16, height: 6.5)).fill()
            NSGraphicsContext.current?.compositingOperation = .clear
            NSBezierPath(ovalIn: NSRect(x: 4.5, y: 5.2, width: 13, height: 4.1)).fill()
            NSGraphicsContext.current?.compositingOperation = .sourceOver
            NSColor.black.withAlphaComponent(0.45).setFill()
            NSBezierPath(ovalIn: NSRect(x: 4.5, y: 5.2, width: 13, height: 4.1)).fill()
            NSColor.black.setStroke()
            for x in [0.6, 18.4] {
                let h = NSBezierPath(ovalIn: NSRect(x: x, y: 5.6, width: 3, height: 2.6))
                h.lineWidth = 1.3
                h.stroke()
            }
            return true
        }
        img.isTemplate = true
        return img
    }()
}

struct MenuBarView: View {
    @Bindable var model: AppModel
    @Environment(\.openSettings) private var openSettings
    @AppStorage(Key.enabled) private var enabled = true
    @AppStorage(Key.target) private var target = 82.0
    @AppStorage(Key.eCoresFirst) private var eCoresFirst = true
    @AppStorage(Key.gameMode) private var gameMode = true
    @AppStorage(Key.autoRefresh) private var autoRefresh = true
    @AppStorage(Key.tempUnit) private var tempUnit = "auto" // re-renders when the unit changes
    @AppStorage(Key.refreshInterval) private var refreshInterval = 10.0
    @AppStorage(Key.listWindow) private var listWindow = 10.0
    @State private var menuWindow: NSWindow?
    @State private var contentHeight: CGFloat = 0
    @State private var hoverTime: Date?
    @State private var hoveredRow: String?
    @State private var editingTarget = false
    @State private var overTarget = false
    @State private var scrollMonitor: Any?
    @State private var scrollAccum: CGFloat = 0
    @FocusState private var targetFocused: Bool

    static let targetRange = 65.0...95.0
    static let maxRows = 4
    static let rowHeight: CGFloat = 36

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if model.sample?.usingFallback == true {
                Label("Sin sensores: temperatura aproximada", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange).padding(.horizontal, 4).padding(.top, 6)
                    .help("Ningún sensor HID coincide con los filtros; se usa el estado térmico de macOS")
            }
            chart.padding(.top, 10)
            processList
            Divider().padding(.vertical, 6).padding(.horizontal, 4)
            menuRows
        }
        .padding(12)
        .frame(width: 320)
        .background(WindowVisibility(onChange: { visible in
                                         model.menuVisible = visible
                                         if !visible { editingTarget = false }
                                     },
                                     onWindow: { menuWindow = $0; fitWindow(to: contentHeight) }))
        // The menu window keeps the height it opened with; rows coming and going would be cut off
        // at the bottom or leave a gap, so the window follows the content.
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { h in
            contentHeight = h
            fitWindow(to: h)
        }
        .onChange(of: enabled) { _, on in if !on { model.resumeAll() } } // release now, not at next tick
        .onChange(of: editingTarget) { _, on in
            targetFocused = on
            if on { startScrollMonitor() } else { stopScrollMonitor() }
        }
        .onChange(of: targetFocused) { _, focused in if !focused { editingTarget = false } }
        .task(id: "\(autoRefresh)-\(refreshInterval)") {
            while autoRefresh, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(clamp(refreshInterval, Limits.refreshInterval)))
                if autoRefresh { model.refreshProcessList() }
            }
        }
    }

    // MARK: Header

    /// Temperature on the left; on the right what the control is doing (power, dot, state) and up to where (target).
    private var header: some View {
        HStack(alignment: .center, spacing: 8) {
            Text(model.sample.map { degrees($0.dieSmoothed) } ?? "–")
                .font(.system(size: 40, weight: .semibold)).monospacedDigit()
                .lineLimit(1).fixedSize()
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 5) {
                HStack(spacing: 6) {
                    if let w = model.power { Text("\(dec(w)) W").foregroundStyle(Ink.secondary).monospacedDigit() }
                    Circle().fill(status.color).frame(width: 8, height: 8).padding(.leading, 4)
                    Text(status.text).fontWeight(.medium)
                }
                .lineLimit(1).minimumScaleFactor(0.8)
                .accessibilityElement(children: .combine)
                targetControl
            }
        }
        .padding(.horizontal, 4).padding(.top, 2)
    }

    private var status: (text: String, color: Color) {
        if !enabled { return (String(localized: "Control desactivado"), Ink.secondary) }
        let p = model.pressure
        return switch p {
        case .none: (p.label, Color(nsColor: p.color))
        case .limiting: (String(localized: "Limitando \(model.targets.count)"), Color(nsColor: p.color))
        case .atLimit: (p.label, Color(nsColor: p.color))
        }
    }

    // MARK: Target

    /// "Objetivo 82° ⌄"; a click turns it into − 82° +, adjusted by 1 with the buttons, the scroll wheel or the arrows.
    /// Both states share one slot, so the window never changes height.
    private var targetControl: some View {
        ZStack(alignment: .trailing) {
            Button { editingTarget = true } label: {
                HStack(spacing: 3) {
                    Text("Objetivo") + Text(verbatim: " \(degrees(target))")
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                }
                .padding(.horizontal, 5).padding(.vertical, 2)
                .background(Color.primary.opacity(overTarget ? 0.1 : 0.05), in: .rect(cornerRadius: 5))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(editingTarget ? 0 : 1)
            .allowsHitTesting(!editingTarget)
            .accessibilityHidden(editingTarget)
            HStack(spacing: 5) {
                Text("Objetivo")
                HStack(spacing: 0) {
                    stepButton("minus", -1, "Bajar objetivo")
                    Divider().frame(height: 12)
                    Button { editingTarget = false } label: {
                        Text(degrees(target)).foregroundStyle(.primary).frame(minWidth: 30)
                    }
                    .buttonStyle(.plain)
                    Divider().frame(height: 12)
                    stepButton("plus", 1, "Subir objetivo")
                }
                .padding(.vertical, 1)
                .background(.background, in: .rect(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.separator))
            }
            .focusable(editingTarget)
            .focused($targetFocused)
            .focusEffectDisabled()
            .onKeyPress(keys: [.upArrow, .rightArrow, .downArrow, .leftArrow]) { press in
                step([.upArrow, .rightArrow].contains(press.key) ? 1 : -1)
                return .handled
            }
            .onKeyPress(keys: [.return, .escape]) { _ in editingTarget = false; return .handled }
            .opacity(editingTarget ? 1 : 0)
            .allowsHitTesting(editingTarget)
            .accessibilityHidden(!editingTarget)
        }
        .foregroundStyle(Ink.secondary).monospacedDigit()
        .onHover { overTarget = $0 }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.5)
        .help(targetInfo)
    }

    private func stepButton(_ symbol: String, _ delta: Double, _ label: LocalizedStringKey) -> some View {
        Button { step(delta) } label: {
            Image(systemName: symbol).font(.system(size: 9, weight: .semibold)).frame(width: 20, height: 16).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(label))
    }

    /// Target is stored in °C; one step is 1 °C.
    private func step(_ delta: Double) {
        target = clamp(target.rounded() + delta, Self.targetRange)
    }

    /// SwiftUI has no scroll-wheel event on macOS 14, so a local monitor, live only while editing.
    private func startScrollMonitor() {
        stopScrollMonitor()
        scrollAccum = 0
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            let coasting = !event.momentumPhase.isEmpty
            // Wheel up or fingers up raises it, whatever the natural-scrolling setting.
            let raw = event.isDirectionInvertedFromDevice ? -event.scrollingDeltaY : event.scrollingDeltaY
            let precise = event.hasPreciseScrollingDeltas
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard overTarget else { return false }
                guard !coasting else { return true } // a flick's coasting would run on for 20°
                // A trackpad sends dozens of small deltas per swipe: about 10 pt per degree.
                scrollAccum += precise ? raw / 10 : raw
                while abs(scrollAccum) >= 1 {
                    let d: CGFloat = scrollAccum > 0 ? 1 : -1
                    step(d)
                    scrollAccum -= d
                }
                return true
            }
            return consumed ? nil : event
        }
    }

    private func stopScrollMonitor() {
        if let m = scrollMonitor { NSEvent.removeMonitor(m) }
        scrollMonitor = nil
    }

    private var targetInfo: String {
        let t = Int(target)
        let eCores = eCoresFirst
            ? String(localized: "• Desde \(temp(Double(t - 2))): los procesos pesados pasan a los núcleos de eficiencia (más lentos y fríos).") + "\n"
            : ""
        return String(localized: """
        Se mide la temperatura más alta del chip y se promedia durante ~1 minuto: el calor del chasis depende de la potencia sostenida, no de los picos de unos segundos.

        • Por debajo de \(temp(Double(t - 2))): no se limita nada.
        \(eCores)• Por encima de \(temp(Double(t))): además se pausan a intervalos, más cuanto más se supere.

        Más alto = más rendimiento y chasis más caliente. Más bajo = más fresco y más lento.
        """)
    }

    // MARK: Chart

    private var windowMinutes: Int { Int(clamp(listWindow, Limits.listWindow)) }

    /// The chart covers the same span as the process list's window.
    private var chartHistory: [HistoryPoint] {
        let start = Date().addingTimeInterval(-Double(windowMinutes) * 60)
        return model.history.filter { $0.time >= start }
    }

    /// The history sample nearest the pointer, while hovering the chart.
    private var hovered: HistoryPoint? {
        guard let t = hoverTime else { return nil }
        return chartHistory.min { abs($0.time.timeIntervalSince(t)) < abs($1.time.timeIntervalSince(t)) }
    }

    /// Smoothed temperature and the target, no axes: the hover line below gives exact values.
    private var chart: some View {
        let points = chartHistory
        let values = points.map { displayTemp($0.smoothed) } + [displayTemp(target)]
        let lo = (values.min() ?? 0) - 3, hi = (values.max() ?? 0) + 2
        return VStack(alignment: .leading, spacing: 3) {
            Chart {
                ForEach(points) { p in
                    AreaMark(x: .value("t", p.time), yStart: .value("°", lo), yEnd: .value("°", displayTemp(p.smoothed)))
                        .foregroundStyle(status.color.opacity(0.12))
                    LineMark(x: .value("t", p.time), y: .value("°", displayTemp(p.smoothed)))
                        .foregroundStyle(.red).lineStyle(StrokeStyle(lineWidth: 1.6))
                }
                RuleMark(y: .value("objetivo", displayTemp(target)))
                    .foregroundStyle(editingTarget ? Color.blue : Color.secondary.opacity(0.7))
                    .lineStyle(StrokeStyle(lineWidth: editingTarget ? 1.5 : 1, dash: [3, 3]))
                if let h = hovered {
                    RuleMark(x: .value("t", h.time)).foregroundStyle(.secondary.opacity(0.6))
                    PointMark(x: .value("t", h.time), y: .value("°", displayTemp(h.smoothed))).foregroundStyle(.red).symbolSize(20)
                }
            }
            .chartXAxis(.hidden)
            .chartYAxis(.hidden)
            .chartYScale(domain: lo...hi)
            .chartOverlay(content: hoverTracker)
            .frame(height: 46)
            HStack(spacing: 0) {
                if let h = hovered {
                    Text(h.time, format: .dateTime.hour().minute().second())
                    Text(verbatim: " · \(degrees(h.smoothed, 1)) · ")
                    Text("Máx. chip") + Text(verbatim: " \(degrees(h.dieMax, 1))")
                    if let w = h.power { Text(verbatim: " · \(dec(w)) W") }
                } else {
                    Text("últimos \(windowMinutes) min")
                }
                Spacer(minLength: 4)
                if model.dryRun { Text("SIMULACIÓN").bold().foregroundStyle(.orange) }
            }
            .font(.caption2).foregroundStyle(Ink.tertiary).monospacedDigit().lineLimit(1)
        }
        .padding(.horizontal, 4)
    }

    /// Maps the pointer to a time on the plot.
    private func hoverTracker(_ proxy: ChartProxy) -> some View {
        GeometryReader { geo in
            Rectangle().fill(.clear).contentShape(Rectangle())
                .onContinuousHover { phase in
                    guard case .active(let loc) = phase, let plot = proxy.plotFrame else { hoverTime = nil; return }
                    hoverTime = proxy.value(atX: loc.x - geo[plot].minX, as: Date.self)
                }
        }
    }

    // MARK: Process list

    private var processList: some View {
        let rows = Array(model.monitored.prefix(Self.maxRows))
        return VStack(alignment: .leading, spacing: 0) {
            Text("Exigiendo ahora").font(.caption.weight(.semibold)).foregroundStyle(Ink.secondary)
                .padding(.horizontal, 4).padding(.top, 12).padding(.bottom, 4)
            if rows.isEmpty {
                Text("Nada exigente ahora mismo").font(.caption).foregroundStyle(Ink.secondary)
                    .padding(.horizontal, 6).frame(height: Self.rowHeight)
                    .transition(.opacity)
            }
            ForEach(rows) { processRow($0) }
        }
        .animation(.easeInOut(duration: 0.8), value: rows.map(\.id))
    }

    /// The pill gives way to the "Ilimitado" switch while the pointer is on the row.
    private func processRow(_ m: MonitoredGroup) -> some View {
        let canToggle = m.state != .system // system rows are never limited anyway
        let showSwitch = canToggle && hoveredRow == m.id
        return HStack(spacing: 9) {
            AppIcon(group: m.group, system: m.state == .system)
            VStack(alignment: .leading, spacing: 1) {
                Text(m.group.name).fontWeight(.medium).lineLimit(1)
                    .foregroundStyle(m.state == .system ? Ink.secondary : .primary)
                Text(usage(m)).font(.caption2).foregroundStyle(Ink.secondary).monospacedDigit().lineLimit(1)
            }
            Spacer(minLength: 4)
            ZStack(alignment: .trailing) {
                StateBadge(text: badgeText(m.state), tint: badgeTint(m.state))
                    .opacity(showSwitch ? 0 : 1)
                HStack(spacing: 6) {
                    Text("Ilimitado").font(.caption2).foregroundStyle(Ink.secondary)
                    Toggle("Ilimitado", isOn: Binding(get: { m.state == .unlimited },
                                                     set: { model.setUnlimited(m.group, $0) }))
                        .labelsHidden().toggleStyle(.switch).controlSize(.mini)
                }
                .opacity(showSwitch ? 1 : 0)
                .allowsHitTesting(showSwitch)
                .accessibilityHidden(true) // the row's action below stands in for it
            }
        }
        .padding(.horizontal, 6)
        .frame(height: Self.rowHeight)
        .background(showSwitch ? Color.primary.opacity(0.06) : .clear, in: .rect(cornerRadius: 6))
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { hoveredRow = m.id } else if hoveredRow == m.id { hoveredRow = nil }
        }
        .help(canToggle ? String(localized: "Ilimitado: nunca se limitará (se recuerda por nombre)") : String(localized: "Componente del sistema: nunca se limita"))
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: Text("Ilimitado")) {
            if canToggle { model.setUnlimited(m.group, m.state != .unlimited) }
        }
        .transition(.opacity)
    }

    /// Resizes the menu window to `height` of content, top edge fixed, in step with the rows' animation.
    private func fitWindow(to height: CGFloat) {
        guard let w = menuWindow, height > 0 else { return }
        let f = w.frame
        let target = w.frameRect(forContentRect: NSRect(x: 0, y: 0, width: w.contentRect(forFrameRect: f).width, height: height)).height
        guard abs(target - f.height) > 0.5 else { return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.8
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            w.animator().setFrame(NSRect(x: f.minX, y: f.maxY - target, width: f.width, height: target), display: true)
        } completionHandler: {
            // AppKit runs this on the main thread. The shadow keeps the old outline otherwise.
            MainActor.assumeIsolated { w.invalidateShadow() }
        }
    }

    /// "CPU 85 % (máx. 310 %) · GPU 4 %": smoothed use now and its peak in the window (the list's order).
    /// GPU only when it reached 1 %, and without its peak, to fit the narrower menu.
    private func usage(_ m: MonitoredGroup) -> String {
        let cpu = "CPU " + String(localized: "\(percent(m.cpu)) (máx. \(percent(m.peakCPU)))")
        guard let peakGPU = m.peakGPU, peakGPU >= 0.01 else { return cpu }
        return cpu + " · GPU " + percent(m.gpu ?? 0)
    }

    private func badgeText(_ s: ProcessState) -> String {
        switch s {
        case .limited: model.duty < 1 ? String(localized: "Limitado \(percent(model.duty))") : String(localized: "Limitado")
        case .unlimited: String(localized: "Ilimitado")
        case .foreground: String(localized: "Primer plano")
        case .system: String(localized: "Sistema")
        case .normal: String(localized: "Sin limitar")
        }
    }

    private func badgeTint(_ s: ProcessState) -> NSColor? {
        switch s {
        case .limited: .systemOrange
        case .unlimited: .systemGreen
        case .foreground: .systemBlue
        case .system, .normal: nil
        }
    }

    // MARK: Menu rows

    private var menuRows: some View {
        VStack(spacing: 0) {
            switchRow(isOn: $enabled) { Text("Control automático") }
                .help("Pasa los procesos pesados a los núcleos de eficiencia y los pausa a intervalos")
            switchRow(isOn: $gameMode) {
                Text("Modo juego") + Text(verbatim: model.gameName.map { " · \($0)" } ?? "").foregroundStyle(Ink.secondary)
            }
            .help("El juego en primer plano nunca se pausa")
            Divider().padding(.vertical, 6).padding(.horizontal, 4)
            Button(action: showSettings) { menuItem("Ajustes…", shortcut: "⌘,") }
                .keyboardShortcut(",", modifiers: .command)
            Button { NSApp.terminate(nil) } label: { menuItem("Salir de Paella", shortcut: "⌘Q") }
                .keyboardShortcut("q", modifiers: .command)
        }
        .buttonStyle(MenuItemStyle())
    }

    private func menuItem(_ title: LocalizedStringKey, shortcut: String) -> some View {
        HStack {
            Text(title)
            Spacer(minLength: 8)
            Text(verbatim: shortcut).foregroundStyle(Ink.tertiary)
        }
    }

    /// A menu row with a switch; a click anywhere on the row flips it.
    private func switchRow(isOn: Binding<Bool>, @ViewBuilder label: () -> some View) -> some View {
        Button { isOn.wrappedValue.toggle() } label: {
            HStack {
                label()
                Spacer(minLength: 8)
                Toggle(isOn: isOn) { label() }.labelsHidden().toggleStyle(.switch).controlSize(.mini)
            }
        }
    }

    private func showSettings() {
        NSApp.keyWindow?.close() // the menu panel is key while open
        NSApp.activate() // menu bar apps must come forward or the window opens behind others
        model.settingsTab = "general"
        openSettings()
    }
}

/// Menu-item look: full-width row, subtle highlight under the pointer.
private struct MenuItemStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Highlighted(pressed: configuration.isPressed) { configuration.label }
    }

    private struct Highlighted<Label: View>: View {
        let pressed: Bool
        @ViewBuilder let label: Label
        @State private var hover = false

        var body: some View {
            label
                .padding(.horizontal, 6).padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(pressed ? 0.12 : hover ? 0.07 : 0), in: .rect(cornerRadius: 5))
                .contentShape(Rectangle())
                .onHover { hover = $0 }
        }
    }
}


/// Slider binding that rounds to `step` itself: a stepped Slider draws a tick per step, too many to read.
func snapped(_ value: Binding<Double>, _ range: ClosedRange<Double>, _ step: Double) -> Binding<Double> {
    Binding(get: { clamp(value.wrappedValue, range) },
            set: { value.wrappedValue = clamp(range.lowerBound + (($0 - range.lowerBound) / step).rounded() * step, range) })
}

func percent(_ x: Double) -> String { "\(Int((x * 100).rounded())) %" }

/// Decimal in the user's locale: 68,2 / 68.2.
func dec(_ x: Double, _ digits: Int = 1) -> String {
    x.formatted(.number.precision(.fractionLength(digits)))
}

/// Reports whether the hosting window (the menu) is on screen.
private struct WindowVisibility: NSViewRepresentable {
    let onChange: @MainActor (Bool) -> Void
    let onWindow: @MainActor (NSWindow?) -> Void

    func makeNSView(context: Context) -> ObserverView {
        let v = ObserverView()
        v.onChange = onChange
        v.onWindow = onWindow
        return v
    }

    func updateNSView(_ v: ObserverView, context: Context) { v.onChange = onChange; v.onWindow = onWindow }

    final class ObserverView: NSView {
        var onChange: (@MainActor (Bool) -> Void)?
        var onWindow: (@MainActor (NSWindow?) -> Void)?
        private var timer: Timer?
        private var last: Bool?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            timer?.invalidate()
            timer = nil
            report()
            Task { @MainActor [onWindow, window] in onWindow?(window) }
            guard window != nil else { return }
            // Polling isVisible: occlusionState proved unreliable here, and there is no order-out notification.
            let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.report() }
            }
            RunLoop.main.add(t, forMode: .common) // keeps firing while the menu is tracking
            timer = t
        }

        private func report() {
            let visible = window?.isVisible == true
            guard visible != last else { return }
            last = visible
            // Defer: this can run during a SwiftUI update pass.
            Task { @MainActor [onChange] in onChange?(visible) }
        }
    }
}

/// The app's own icon; a symbol for system components and command-line tools.
private struct AppIcon: View {
    let group: TargetGroup
    let system: Bool

    var body: some View {
        Group {
            if let path = group.bundles.min() {
                Image(nsImage: NSWorkspace.shared.icon(forFile: path)).resizable()
            } else {
                Image(systemName: system ? "gearshape" : "terminal").foregroundStyle(Ink.secondary)
            }
        }
        .frame(width: 22, height: 22)
        .accessibilityHidden(true)
    }
}

// MARK: Colours

/// Text and badge colours for the menu window.
///
/// The menu window is a translucent material. SwiftUI draws `.secondary`/`.tertiary` on it with vibrancy,
/// which blends them with whatever is behind the window: over a warm wallpaper they turn brown or orange
/// and lose contrast. These colours are plain greys with alpha (no vibrancy), darker or lighter with
/// Increase Contrast, so they read the same over any wallpaper, in light and dark mode.
enum Ink {
    static let secondary = Color(nsColor: gray(0.64, increased: 0.82))
    static let tertiary = Color(nsColor: gray(0.48, increased: 0.70))

    /// Badge text: the tint darkened (light mode) or lightened (dark mode) until it reads on the badge.
    static func badgeText(_ tint: NSColor) -> Color {
        Color(nsColor: dynamic { dark, increased in
            dark ? tint.mixed(with: .white, increased ? 0.45 : 0.25)
                 : tint.mixed(with: .black, increased ? 0.62 : 0.45)
        })
    }

    /// Badge fill: a near-opaque base, so the wallpaper does not show through, with a wash of the tint on top.
    static let badgeBase = Color(nsColor: dynamic { dark, increased in
        dark ? NSColor(white: 0.16, alpha: increased ? 1 : 0.85) : NSColor(white: 1, alpha: increased ? 1 : 0.85)
    })

    static var increaseContrast: Bool { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }

    private static func gray(_ alpha: CGFloat, increased: CGFloat) -> NSColor {
        dynamic { dark, inc in NSColor(white: dark ? 1 : 0, alpha: inc ? increased : alpha) }
    }

    /// Resolved per appearance at draw time: light or dark, and whether Increase Contrast is on.
    private static func dynamic(_ make: @escaping (_ dark: Bool, _ increased: Bool) -> NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            let match = appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua])
            let dark = match == .darkAqua || match == .accessibilityHighContrastDarkAqua
            let increased = match == .accessibilityHighContrastAqua || match == .accessibilityHighContrastDarkAqua
                || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            return make(dark, increased)
        }
    }
}

private extension NSColor {
    func mixed(with other: NSColor, _ fraction: CGFloat) -> NSColor {
        (usingColorSpace(.sRGB) ?? self).blended(withFraction: fraction, of: other) ?? self
    }
}

/// State pill: «Ilimitado», «Limitado 40 %», «Sin limitar»… `tint` nil is the neutral one.
struct StateBadge: View {
    let text: String
    let tint: NSColor?
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let fg = tint.map(Ink.badgeText) ?? Ink.secondary
        let increased = contrast == .increased || Ink.increaseContrast
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .foregroundStyle(fg)
            .background {
                Capsule().fill(Ink.badgeBase)
                    .overlay(Capsule().fill(Color(nsColor: tint ?? .gray).opacity(increased ? 0.24 : 0.16)))
                    .overlay { if increased { Capsule().strokeBorder(fg.opacity(0.7), lineWidth: 1) } }
            }
            .fixedSize()
    }
}
