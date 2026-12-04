// Printer Status — a menu bar app for the HP LaserJet CP1025 (native foo2zjs driver).
// Build: see build.sh in this folder.

import SwiftUI
import IOKit
import ServiceManagement
import UserNotifications

/// Matches the CP1025's USB device URI in `lpstat -v`.
let deviceURIMatch = "LaserJet%20CP1025"
let printerDisplayName = "HP LaserJet CP1025"
let usbVendorID = 0x03F0
let usbProductID = 0x0B2A

// MARK: - Model

struct PrintJob: Identifiable, Equatable {
    let id: String      // e.g. HP_LaserJet_CP1025_native-9
    let owner: String
    let size: String
    let submitted: String
    var status: String
    var number: String { id.components(separatedBy: "-").last ?? id }
}

enum QueueState: Equatable {
    case idle, printing(String), stopped, missing, unknown
    var label: String {
        switch self {
        case .idle: return "Ready"
        case .printing: return "Printing"
        case .stopped: return "Stopped"
        case .missing: return "Not set up"
        case .unknown: return "Checking…"
        }
    }
}

enum Overall { case ready, printing, problem, offline, checking }

/// One consumable reported by the printer over HP LEDM (ConsumableConfigDyn.xml).
struct Supply: Identifiable, Equatable {
    let id: String          // K, C, M, Y, OPC
    let percent: Int?
    let state: String       // ok, low, veryLow, empty, …
    let partNumber: String
    let brand: String       // "clone" for non-HP
    let type: String        // tonerCartridge, imageDrum

    var name: String {
        switch id {
        case "K": return "Black"
        case "C": return "Cyan"
        case "M": return "Magenta"
        case "Y": return "Yellow"
        case "OPC": return "Imaging drum"
        default: return id
        }
    }
    var color: Color {
        switch id {
        case "K": return .primary
        case "C": return Color(red: 0.0, green: 0.68, blue: 0.94)
        case "M": return Color(red: 0.90, green: 0.0, blue: 0.55)
        case "Y": return Color(red: 0.98, green: 0.82, blue: 0.0)
        default: return .gray
        }
    }
    var isLow: Bool { (percent ?? 100) <= 10 || ["low", "veryLow", "empty"].contains(state) }
    var isNonHP: Bool { brand.lowercased() == "clone" }
}

/// A printer alert from ProductStatusDyn.xml.
struct DeviceAlert: Identifiable, Equatable {
    let id: String
    let severity: String
    let colors: [String]
    var text: String {
        let what: String
        switch id {
        case "nonHPSupplyDetected": what = "Non-HP cartridge"
        case "incompatibleConsumable": what = "Cartridge not recognised"
        case "tonerLow", "consumableLow": what = "Toner low"
        case "tonerVeryLow", "consumableVeryLow": what = "Toner very low"
        case "tonerEmpty", "consumableEmpty": what = "Toner empty"
        case "jam", "paperJam": what = "Paper jam"
        case "mediaEmpty", "trayEmpty", "inputTrayEmpty": what = "Out of paper"
        case "doorOpen", "coverOpen": what = "Door open"
        default:
            // camelCase -> words
            what = id.replacingOccurrences(of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression)
                .capitalized
        }
        return colors.isEmpty ? what : "\(what) (\(colors.joined(separator: ", ")))"
    }
}

struct Snapshot: Equatable {
    var queueName: String?
    var usbConnected = false
    var queue: QueueState = .unknown
    var accepting = true
    var message = ""
    var alerts: [String] = []
    var jobs: [PrintJob] = []
    var isDefault = false
}

@MainActor
final class PrinterMonitor: ObservableObject {
    @Published var snap = Snapshot()
    @Published var lastUpdated: Date?
    @Published var actionMessage: String?
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled
    @Published var supplies: [Supply] = []
    @Published var deviceAlerts: [DeviceAlert] = []
    @Published var suppliesUpdated: Date?
    @Published var suppliesError: String?

    private var timer: Timer?
    private var suppliesTimer: Timer?
    private var previous: Snapshot?
    private var lowNotified = Set<String>()
    private var fetchingSupplies = false

    init() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        // `open -a "Printer Status" --args --enable-login-item` / `--disable-login-item`
        if CommandLine.arguments.contains("--enable-login-item") { setLaunchAtLogin(true) }
        if CommandLine.arguments.contains("--disable-login-item") { setLaunchAtLogin(false) }
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        refreshSupplies()
        suppliesTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshSupplies() }
        }
    }

    // MARK: Toner / supplies (HP LEDM over USB)

    func refreshSupplies() {
        guard !fetchingSupplies else { return }
        guard let helper = Bundle.main.path(forAuxiliaryExecutable: "ledmquery") else {
            suppliesError = "Toner helper missing from app bundle"
            return
        }
        fetchingSupplies = true
        Task.detached(priority: .utility) {
            let usb = PrinterMonitor.usbPresent()
            var supplies: [Supply]? = nil
            var alerts: [DeviceAlert]? = nil
            var err: String? = nil
            if !usb {
                err = "Printer not connected"
            } else {
                let c = PrinterMonitor.shell([helper, "/DevMgmt/ConsumableConfigDyn.xml"])
                if c.status == 0 { supplies = PrinterMonitor.parseSupplies(c.output) }
                else { err = "Printer didn't report toner levels" }
                let s = PrinterMonitor.shell([helper, "/DevMgmt/ProductStatusDyn.xml"])
                if s.status == 0 { alerts = PrinterMonitor.parseAlerts(s.output) }
            }
            let (newSupplies, newAlerts, newErr) = (supplies, alerts, err)
            await MainActor.run {
                self.fetchingSupplies = false
                self.suppliesError = newErr
                if let supplies = newSupplies {
                    self.notifyLowToner(supplies)
                    self.supplies = supplies
                    self.suppliesUpdated = Date()
                }
                if let alerts = newAlerts { self.deviceAlerts = alerts }
            }
        }
    }

    private func notifyLowToner(_ new: [Supply]) {
        for s in new {
            if s.isLow && !lowNotified.contains(s.id) {
                lowNotified.insert(s.id)
                let pct = s.percent.map { "\($0)%" } ?? s.state
                notify("\(s.name) \(s.type == "imageDrum" ? "drum" : "toner") low",
                       "\(printerDisplayName): \(s.name) is at \(pct). Part \(s.partNumber).")
            } else if !s.isLow {
                lowNotified.remove(s.id)
            }
        }
    }

    nonisolated static func tag(_ name: String, in xml: String) -> String? {
        guard let r = xml.range(of: "<[a-zA-Z]+:\(name)>([^<]*)</[a-zA-Z]+:\(name)>",
                                options: .regularExpression) else { return nil }
        let m = String(xml[r])
        guard let open = m.range(of: ">"), let close = m.range(of: "</", options: .backwards) else { return nil }
        return String(m[open.upperBound..<close.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated static func blocks(_ name: String, in xml: String) -> [String] {
        xml.components(separatedBy: "<\(name)>").dropFirst()
            .compactMap { $0.components(separatedBy: "</\(name)>").first }
    }

    nonisolated static func parseSupplies(_ xml: String) -> [Supply] {
        let order = ["K", "C", "M", "Y", "OPC"]
        return blocks("ccdyn:ConsumableInfo", in: xml).compactMap { b in
            guard let label = tag("ConsumableLabelCode", in: b) else { return nil }
            return Supply(id: label,
                          percent: tag("ConsumablePercentageLevelRemaining", in: b).flatMap { Int($0) },
                          state: tag("ConsumableState", in: b) ?? "",
                          partNumber: tag("ProductNumber", in: b) ?? "unknown",
                          brand: tag("Brand", in: b) ?? "",
                          type: tag("ConsumableTypeEnum", in: b) ?? "")
        }.sorted { (order.firstIndex(of: $0.id) ?? 99) < (order.firstIndex(of: $1.id) ?? 99) }
    }

    nonisolated static func parseAlerts(_ xml: String) -> [DeviceAlert] {
        blocks("psdyn:Alert", in: xml).compactMap { b in
            guard let id = tag("ProductStatusAlertID", in: b) else { return nil }
            let colors = blocks("ad:AlertDetailsMarkerColor", in: b).map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return DeviceAlert(id: id, severity: tag("Severity", in: b) ?? "", colors: colors)
        }
    }

    var overall: Overall {
        if case .unknown = snap.queue { return .checking }
        if !snap.usbConnected { return .offline }
        switch snap.queue {
        case .stopped, .missing: return .problem
        case .printing: return looksLikeError(snap.message) ? .problem : .printing
        default: return looksLikeError(snap.message) ? .problem : .ready
        }
    }

    var headline: String {
        switch overall {
        case .checking: return "Checking…"
        case .offline: return "Printer not connected"
        case .ready: return "Ready"
        case .printing: return "Printing"
        case .problem:
            if case .missing = snap.queue { return "Printer not set up" }
            if case .stopped = snap.queue { return "Printer stopped" }
            return "Problem"
        }
    }

    var menuBarSymbol: String {
        switch overall {
        case .ready, .checking: return "printer"
        case .printing: return "printer.filled.and.paper"
        case .problem, .offline: return "exclamationmark.triangle"
        }
    }

    func refresh() {
        Task.detached(priority: .utility) {
            let s = PrinterMonitor.collect()
            await MainActor.run {
                self.notifyChanges(from: self.previous, to: s)
                self.previous = s
                if s != self.snap { self.snap = s }
                self.lastUpdated = Date()
            }
        }
    }

    // MARK: Actions

    func printTestPage() {
        let text = """
        Printer Status — test page

        \(printerDisplayName)
        \(Date().formatted(date: .complete, time: .standard))

        If you can read this, the printer is working.
        """
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("printer-status-test.txt")
        try? text.write(to: url, atomically: true, encoding: .utf8)
        guard let queueName = snap.queueName else { return }
        run(["/usr/bin/lp", "-d", queueName, "-t", "Printer Status test page", url.path],
            success: "Test page sent")
    }

    func cancelAllJobs() {
        guard let queueName = snap.queueName else { return }
        run(["/usr/bin/cancel", "-a", queueName], success: "All jobs cancelled")
    }

    func cancel(_ job: PrintJob) {
        run(["/usr/bin/cancel", job.id], success: "Job \(job.number) cancelled")
    }

    func resumePrinter() {
        guard let queueName = snap.queueName else { return }
        run(["/usr/sbin/cupsenable", queueName], success: "Printer resumed") {
            _ = PrinterMonitor.shell(["/usr/sbin/cupsaccept", queueName])
        }
    }

    func openPrinterSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Print-Scan-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            actionMessage = "Couldn't change login item: \(error.localizedDescription)"
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    private func run(_ args: [String], success: String, then: (@Sendable () -> Void)? = nil) {
        Task.detached {
            let r = PrinterMonitor.shell(args)
            then?()
            await MainActor.run {
                self.actionMessage = r.status == 0 ? success
                    : "Failed: \(r.output.trimmingCharacters(in: .whitespacesAndNewlines))"
                self.refresh()
            }
            try? await Task.sleep(for: .seconds(4))
            await MainActor.run { self.actionMessage = nil }
        }
    }

    // MARK: Notifications

    private func notifyChanges(from old: Snapshot?, to new: Snapshot) {
        guard let old else { return }
        if old.usbConnected && !new.usbConnected {
            notify("Printer disconnected", "\(printerDisplayName) is no longer connected over USB.")
        } else if !old.usbConnected && new.usbConnected {
            notify("Printer connected", "\(printerDisplayName) is connected.")
            refreshSupplies()
        }
        if old.queue != .stopped && new.queue == .stopped {
            notify("Printer stopped", new.message.isEmpty ? "The print queue has stopped." : new.message)
        }
        if !looksLikeError(old.message) && looksLikeError(new.message) {
            notify("Printing problem", new.message)
        }
        let finished = Set(old.jobs.map(\.id)).subtracting(new.jobs.map(\.id))
        if !finished.isEmpty && new.jobs.isEmpty && !looksLikeError(new.message) {
            notify("Printing finished", finished.count == 1 ? "Your job has been sent to the printer."
                   : "\(finished.count) jobs have been sent to the printer.")
        }
    }

    private func notify(_ title: String, _ body: String) {
        let c = UNMutableNotificationContent()
        c.title = title; c.body = body; c.sound = .default
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    // MARK: Data collection (runs off the main thread)

    nonisolated static func collect() -> Snapshot {
        var s = Snapshot()
        s.usbConnected = usbPresent()

        guard let queueName = findQueue() else {
            s.queue = .missing
            return s
        }
        s.queueName = queueName
        let p = shell(["/usr/bin/lpstat", "-l", "-p", queueName])
        if p.status != 0 || p.output.isEmpty {
            s.queue = .missing
            return s
        }
        let lines = p.output.components(separatedBy: "\n")
        let first = lines.first ?? ""
        if first.contains("disabled") {
            s.queue = .stopped
        } else if let r = first.range(of: "now printing ") {
            let job = first[r.upperBound...].components(separatedBy: ".").first ?? ""
            s.queue = .printing(job)
        } else if first.contains("is idle") {
            s.queue = .idle
        }
        let knownKeys = ["Form mounted", "Content types", "Printer types", "Description", "Alerts",
                         "Location", "Connection", "Interface", "On fault", "After fault",
                         "Users allowed", "Forms allowed", "Banner required", "Charset sets",
                         "Default pitch", "Default page size", "Default port settings"]
        if lines.count > 1 {
            let second = lines[1].trimmingCharacters(in: .whitespaces)
            if !second.isEmpty && !knownKeys.contains(where: { second.hasPrefix($0 + ":") }) {
                s.message = second
            }
        }
        if let a = lines.first(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("Alerts:") }) {
            s.alerts = a.replacingOccurrences(of: "Alerts:", with: "")
                .split(separator: " ").map(String.init)
                .filter { $0 != "none" && $0 != "job-printing" && $0 != "processing-to-stop-point" }
        }

        let acc = shell(["/usr/bin/lpstat", "-a", queueName]).output
        s.accepting = !acc.contains("not accepting")
        s.isDefault = shell(["/usr/bin/lpstat", "-d"]).output
            .trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(": " + queueName)

        let o = shell(["/usr/bin/lpstat", "-l", "-o", queueName]).output
        var jobs: [PrintJob] = []
        for line in o.components(separatedBy: "\n") where !line.isEmpty {
            if line.hasPrefix("\t") || line.hasPrefix(" ") {
                let t = line.trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("Status:"), !jobs.isEmpty {
                    jobs[jobs.count - 1].status = t.replacingOccurrences(of: "Status:", with: "")
                        .trimmingCharacters(in: .whitespaces)
                }
                continue
            }
            let parts = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard parts.count >= 3 else { continue }
            let bytes = Int64(parts[2]) ?? 0
            jobs.append(PrintJob(id: parts[0], owner: parts[1],
                                 size: ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file),
                                 submitted: parts.dropFirst(3).joined(separator: " "),
                                 status: ""))
        }
        s.jobs = jobs
        return s
    }

    /// Finds the print queue for the CP1025, preferring one that uses the foo2zjs driver.
    nonisolated static func findQueue() -> String? {
        let out = shell(["/usr/bin/lpstat", "-v"]).output
        var candidates: [String] = []
        for line in out.components(separatedBy: "\n") where line.contains(deviceURIMatch) {
            // "device for NAME: usb://..."
            guard line.hasPrefix("device for "), let colon = line.range(of: ": ") else { continue }
            let name = String(line[line.index(line.startIndex, offsetBy: 11)..<colon.lowerBound])
            candidates.append(name)
        }
        if let native = candidates.first(where: { name in
            let ppd = (try? String(contentsOfFile: "/etc/cups/ppd/\(name).ppd", encoding: .isoLatin1)) ?? ""
            return ppd.contains("foo2zjs")
        }) { return native }
        return candidates.first
    }

    nonisolated static func usbPresent() -> Bool {
        guard let match = IOServiceMatching("IOUSBHostDevice") as NSMutableDictionary? else { return false }
        match["idVendor"] = usbVendorID
        match["idProduct"] = usbProductID
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &it) == KERN_SUCCESS else { return false }
        defer { IOObjectRelease(it) }
        let svc = IOIteratorNext(it)
        if svc != 0 { IOObjectRelease(svc); return true }
        return false
    }

    nonisolated static func shell(_ args: [String]) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: args[0])
        p.arguments = Array(args.dropFirst())
        p.environment = ["LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (-1, error.localizedDescription) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}

func looksLikeError(_ msg: String) -> Bool {
    let m = msg.lowercased()
    return ["fail", "error", "crash", "unable", "offline", "not responding", "jam", "out of"]
        .contains { m.contains($0) }
}

// MARK: - Views

struct StatusView: View {
    @ObservedObject var monitor: PrinterMonitor

    var statusColor: Color {
        switch monitor.overall {
        case .ready: return .green
        case .printing: return .blue
        case .problem: return .red
        case .offline: return .orange
        case .checking: return .gray
        }
    }

    var body: some View {
        let s = monitor.snap
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                ZStack(alignment: .bottomTrailing) {
                    Image(systemName: "printer.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(.secondary)
                    Circle().fill(statusColor).frame(width: 12, height: 12)
                        .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 2))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(printerDisplayName).font(.headline)
                    Text(monitor.headline).font(.subheadline).foregroundStyle(statusColor)
                }
                Spacer()
            }

            Divider()

            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                row("Connection", s.usbConnected ? "USB connected" : "Not connected — check power and cable",
                    ok: s.usbConnected)
                row("Queue", queueText(s), ok: s.queue != .stopped && s.queue != .missing && s.accepting)
                if !s.message.isEmpty {
                    row("Message", s.message, ok: !looksLikeError(s.message))
                }
                if !s.alerts.isEmpty {
                    row("Alerts", s.alerts.joined(separator: ", "), ok: false)
                }
                row("Default", s.isDefault ? "Yes" : "No", ok: true)
            }
            .font(.callout)

            Divider()

            suppliesSection

            Divider()

            Text(s.jobs.isEmpty ? "No print jobs waiting" : "Print jobs (\(s.jobs.count))")
                .font(.subheadline.weight(.semibold))
            if !s.jobs.isEmpty {
                VStack(spacing: 4) {
                    ForEach(s.jobs) { job in
                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                Text("Job \(job.number) · \(job.owner) · \(job.size)").font(.callout)
                                Text(job.status.isEmpty ? job.submitted : job.status)
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Button { monitor.cancel(job) } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.borderless).help("Cancel this job")
                        }
                    }
                }
            }

            Divider()

            HStack {
                Button("Print Test Page") { monitor.printTestPage() }
                    .disabled(!s.usbConnected || s.queue == .missing)
                if !s.jobs.isEmpty {
                    Button("Cancel All") { monitor.cancelAllJobs() }
                }
                if s.queue == .stopped || !s.accepting {
                    Button("Resume Printer") { monitor.resumePrinter() }
                }
            }
            if let msg = monitor.actionMessage {
                Text(msg).font(.caption).foregroundStyle(.secondary)
            }

            Divider()

            Toggle("Open at login", isOn: Binding(get: { monitor.launchAtLogin },
                                                  set: { monitor.setLaunchAtLogin($0) }))
                .toggleStyle(.checkbox).font(.callout)

            HStack {
                Button("Printer Settings…") { monitor.openPrinterSettings() }
                Spacer()
                if let t = monitor.lastUpdated {
                    Text("Updated \(t.formatted(date: .omitted, time: .standard))")
                        .font(.caption2).foregroundStyle(.tertiary)
                }
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
        .padding(16)
        .frame(width: 340)
    }

    @ViewBuilder
    var suppliesSection: some View {
        HStack {
            Text("Toner").font(.subheadline.weight(.semibold))
            Spacer()
            if let t = monitor.suppliesUpdated {
                Text(t.formatted(date: .omitted, time: .shortened))
                    .font(.caption2).foregroundStyle(.tertiary)
            }
            Button { monitor.refreshSupplies() } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.borderless).help("Refresh toner levels")
        }
        if monitor.supplies.isEmpty {
            Text(monitor.suppliesError ?? "Reading toner levels…")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            VStack(spacing: 7) {
                ForEach(monitor.supplies) { sup in
                    HStack(spacing: 8) {
                        Circle().fill(sup.color).frame(width: 10, height: 10)
                            .overlay(Circle().stroke(.secondary.opacity(0.4), lineWidth: 0.5))
                        Text(sup.name).font(.callout).frame(width: 92, alignment: .leading)
                        ProgressView(value: Double(sup.percent ?? 0), total: 100)
                            .tint(sup.isLow ? .red : sup.color)
                        Text(sup.percent.map { "\($0)%" } ?? "—")
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(sup.isLow ? .red : .primary)
                            .frame(width: 38, alignment: .trailing)
                    }
                    .help("Part \(sup.partNumber)\(sup.isNonHP ? " · non-HP cartridge" : "") · state: \(sup.state)")
                }
            }
            let parts = monitor.supplies.filter { $0.partNumber != "unknown" }
                .map { "\($0.id) \($0.partNumber)" }.joined(separator: " · ")
            if !parts.isEmpty {
                Text("Parts: \(parts)").font(.caption2).foregroundStyle(.secondary)
            }
        }
        if !monitor.deviceAlerts.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(monitor.deviceAlerts) { a in
                    Label(a.text, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            if monitor.deviceAlerts.contains(where: { ["nonHPSupplyDetected", "incompatibleConsumable"].contains($0.id) }) {
                Text("Levels reported for non-HP cartridges may be approximate.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    func queueText(_ s: Snapshot) -> String {
        switch s.queue {
        case .printing(let job): return "Printing job \(job.components(separatedBy: "-").last ?? job)"
        case .stopped: return "Stopped — press Resume Printer"
        case .missing: return "No CP1025 printer set up on this Mac"
        default: return s.accepting ? s.queue.label : "\(s.queue.label), not accepting jobs"
        }
    }

    @ViewBuilder
    func row(_ label: String, _ value: String, ok: Bool) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .foregroundStyle(ok ? .green : .orange)
                Text(value).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - App

@main
struct PrinterStatusApp: App {
    @StateObject private var monitor = PrinterMonitor()

    var body: some Scene {
        MenuBarExtra {
            StatusView(monitor: monitor)
        } label: {
            Image(systemName: monitor.menuBarSymbol)
        }
        .menuBarExtraStyle(.window)
    }
}
