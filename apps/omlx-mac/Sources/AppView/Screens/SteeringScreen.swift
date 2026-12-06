// Steering — activation-steering toggle plus a live detector.
//
// `steering.enabled` is saved through the admin settings API, so the server
// stays the only writer of settings.json. The hooks load at the server's next
// start; the toggle offers the restart button and reports the saved value.
//
// The status endpoint is served by the steering middleware itself under /v1,
// outside /admin/api. It is called directly like the other /v1 probes
// (AskAISettings.remoteModels) rather than through OMLXClient.
//
// Polling is on-screen-only: the `.task` below is cancelled when the view goes
// away.

import SwiftUI

struct SteeringScreen: View {
    @Environment(AppServices.self) private var services
    @State private var vm = SteeringScreenVM()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SteeringToggleSection(vm: vm)
            SteeringBaseModelSection(vm: vm)
            SteeringStatusSection(vm: vm)
            SteeringMetricsSection(vm: vm)
            SteeringWaveformSection(vm: vm)

            FooterBar(error: vm.lastError)
        }
        .task { await vm.run(services: services) }
    }
}

// MARK: - Toggle

private struct SteeringToggleSection: View {
    var vm: SteeringScreenVM

    @Environment(\.omlxTheme) private var theme
    @Environment(AppServices.self) private var services

    private var restartNotice: String? {
        vm.restartRequired
            ? String(localized: "steering.toggle.restart_notice",
                     defaultValue: "Restart the server to apply this change.",
                     comment: "Warning under the steering toggle after it is saved")
            : nil
    }

    var body: some View {
        SectionHeader(
            String(localized: "steering.section.title",
                   defaultValue: "Activation Steering",
                   comment: "Section header for the steering on/off switch"),
            subtitle: String(localized: "steering.section.subtitle",
                             defaultValue: "Serves behaviour variants of one loaded model through steering profiles.",
                             comment: "Subtitle for the steering on/off section")
        )

        ListGroup {
            Row(
                label: String(localized: "steering.toggle.label",
                              defaultValue: "Enable Steering",
                              comment: "Row label for the steering on/off switch"),
                sublabel: String(localized: "steering.toggle.subtitle",
                                 defaultValue: "The server installs the steering hooks when it starts.",
                                 comment: "Sublabel for the steering on/off switch"),
                warning: restartNotice,
                isLast: true
            ) {
                HStack(spacing: 7) {
                    if vm.restartRequired {
                        Button(String(localized: "steering.toggle.restart",
                                      defaultValue: "Restart Server",
                                      comment: "Button that restarts the server to apply the steering toggle")) {
                            Task { await vm.restartServer(services: services) }
                        }
                        .buttonStyle(.omlx(.normal, size: .small))
                    }
                    RowSwitch(isOn: Binding(
                        get: { vm.enabled },
                        set: { next in Task { await vm.setEnabled(next, client: services.client) } }
                    ))
                    .tint(theme.greenDot)
                }
            }
        }
    }
}

// MARK: - Base model

private struct SteeringBaseModelSection: View {
    var vm: SteeringScreenVM

    @Environment(AppServices.self) private var services
    @Environment(\.omlxTheme) private var theme
    @State private var draftAlias = ""
    @State private var editingAlias = false
    @State private var shownAlias = ""
    private static let defaultAlias = "DeepSeek-V4.1-Flash-EGC"

    var body: some View {
        SectionHeader(
            String(localized: "steering.base_model.title",
                   defaultValue: "Base Model",
                   comment: "Section header for the alias target picker"),
            subtitle: String(localized: "steering.base_model.subtitle",
                             defaultValue: "Which loaded checkpoint the alias resolves to. Pick the model you actually serve to avoid steering the wrong one.",
                             comment: "Subtitle for the alias target picker")
        )

        ListGroup {
            Row(
                label: String(localized: "steering.base_model.label",
                              defaultValue: "Alias Target",
                              comment: "Row label for the alias target picker"),
                sublabel: String(localized: "steering.base_model.hint",
                                 defaultValue: "Overrides the base model written in the profile.",
                                 comment: "Sublabel for the alias target picker"),
                isLast: true
            ) {
                Picker("", selection: Binding(
                    get: { vm.effectiveBaseModel ?? "" },
                    set: { next in
                        Task { await vm.setBaseModel(next.isEmpty ? nil : next, client: services.client) }
                    }
                )) {
                    ForEach(vm.baseModelOptions, id: \.self) { id in
                        Text(vm.label(for: id)).tag(id)
                    }
                }
                .labelsHidden()
                .frame(width: 240, alignment: .trailing)
            }

            Row(
                label: String(localized: "steering.alias.label",
                              defaultValue: "Alias",
                              comment: "Row label for renaming the steering alias"),
                sublabel: String(localized: "steering.alias.hint",
                                 defaultValue: "The model id clients request. Renaming it breaks clients that still use the old name.",
                                 comment: "Sublabel for the alias rename field"),
                isLast: true
            ) {
                HStack(spacing: 8) {
                    if editingAlias {
                        TextField("", text: $draftAlias)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 220)
                        Button(String(localized: "steering.alias.save",
                                      defaultValue: "Save",
                                      comment: "Button that commits the new alias")) {
                            do {
                                try vm.renameAlias(shownAlias, to: draftAlias)
                                shownAlias = draftAlias.trimmingCharacters(in: .whitespacesAndNewlines)
                                editingAlias = false
                            } catch {
                                vm.lastError = error.localizedDescription
                            }
                        }
                        .buttonStyle(.omlx(.normal, size: .small))
                    } else {
                        Text(shownAlias)
                            .foregroundStyle(theme.textSecondary)
                            .frame(width: 220, alignment: .leading)
                        Button(String(localized: "steering.alias.edit",
                                      defaultValue: "Edit",
                                      comment: "Button that unlocks the alias field")) {
                            draftAlias = shownAlias
                            editingAlias = true
                        }
                        .buttonStyle(.omlx(.normal, size: .small))
                    }
                }
                .onAppear {
                    let current = vm.status?.readyAliases.first ?? ""
                    shownAlias = current.isEmpty ? Self.defaultAlias : current
                }
                .onChange(of: vm.status?.readyAliases.first) { _, next in
                    if !editingAlias, let next, !next.isEmpty { shownAlias = next }
                }
            }
        }
    }
}

// MARK: - Status

private struct SteeringStatusSection: View {
    var vm: SteeringScreenVM

    @Environment(\.omlxTheme) private var theme

    var body: some View {
        SectionHeader(
            String(localized: "steering.status.title",
                   defaultValue: "Detector",
                   comment: "Section header for the steering detector status"),
            subtitle: statusSubtitle
        )

        ListGroup {
            Row(
                label: String(localized: "steering.status.label",
                              defaultValue: "Status",
                              comment: "Row label for the steering detector status"),
                sublabel: vm.phase.detail,
                isLast: true
            ) {
                StatusPill(status: .custom(
                    color: phaseColor,
                    label: vm.phase.label,
                    fillBg: true
                ))
            }
        }
    }

    private var statusSubtitle: String? {
        guard let status = vm.status else { return nil }
        var parts: [String] = []
        if let version = status.version, !version.isEmpty {
            parts.append(String(localized: "steering.status.plugin",
                                defaultValue: "steering \(version)",
                                comment: "Detector subtitle: steering plugin version; placeholder is the version"))
        }
        if let omlx = status.omlx, !omlx.isEmpty {
            parts.append(String(localized: "steering.status.omlx",
                                defaultValue: "oMLX \(omlx)",
                                comment: "Detector subtitle: oMLX version; placeholder is the version"))
        }
        parts.append(String(localized: "steering.status.modules",
                            defaultValue: "\(String(status.patched?.count ?? 0)) modules patched",
                            comment: "Detector subtitle: number of patched modules; placeholder is the count"))
        return parts.joined(separator: " · ")
    }

    private var phaseColor: Color {
        switch vm.phase {
        case .ready:       return theme.greenDot
        case .inactive:    return theme.amberDot
        case .unreachable: return theme.redDot
        }
    }
}

// MARK: - Metrics

private struct SteeringMetricsSection: View {
    var vm: SteeringScreenVM

    var body: some View {
        SectionHeader(
            String(localized: "steering.metrics.title",
                   defaultValue: "Traffic",
                   comment: "Section header for the steering traffic metrics"),
            subtitle: String(localized: "steering.metrics.subtitle",
                             defaultValue: "Read from /v1/omlx-ecg/status every 2 seconds.",
                             comment: "Subtitle for the steering traffic metrics")
        )

        ListGroup {
            MetricRow(
                label: String(localized: "steering.metrics.aliases",
                              defaultValue: "Ready Aliases",
                              comment: "Row label for the steering alias list"),
                value: vm.aliasSummary,
                isLast: false
            )
            MetricRow(
                label: String(localized: "steering.metrics.requests",
                              defaultValue: "Requests",
                              comment: "Row label for the request counter"),
                value: vm.requests.formatted(),
                isLast: false
            )
            MetricRow(
                label: String(localized: "steering.metrics.forwards",
                              defaultValue: "Steered Forwards",
                              comment: "Row label for the steered-forward counter"),
                value: vm.steeredForwards.formatted(),
                isLast: true
            )
        }
    }
}

private struct MetricRow: View {
    let label: String
    let value: String
    let isLast: Bool

    @Environment(\.omlxTheme) private var theme

    var body: some View {
        Row(label: label, isLast: isLast) {
            Text(value)
                .font(.omlxText(DesignTokens.FontSize.body, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(theme.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }
}

// MARK: - Waveform

private struct SteeringWaveformSection: View {
    var vm: SteeringScreenVM

    var body: some View {
        SectionHeader(
            String(localized: "steering.waveform.title",
                   defaultValue: "Signal",
                   comment: "Section header for the steering ECG waveform"),
            subtitle: String(localized: "steering.waveform.subtitle",
                             defaultValue: "The trace beats faster as requests arrive.",
                             comment: "Subtitle for the steering ECG waveform")
        )

        ListGroup {
            FreeRow(isLast: true, verticalPadding: 12) {
                SteeringECG(phase: vm.phase, load: vm.load)
            }
        }
    }
}

/// A scrolling PQRST trace. The color carries the state; the request rate
/// drives the heart period.
private struct SteeringECG: View {
    let phase: SteeringPhase
    var load = SteeringLoad()

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.omlxTheme) private var theme

    var body: some View {
        TimelineView(.animation(minimumInterval: frameInterval, paused: !animates)) { timeline in
            Canvas { context, size in
                draw(&context, size: size, time: timeline.date.timeIntervalSinceReferenceDate)
            }
        }
        .frame(height: 160)
        .accessibilityLabel(String(localized: "steering.waveform.accessibility",
                                   defaultValue: "Model ECG: \(phase.label)",
                                   comment: "Accessibility label for the model ECG waveform; placeholder is the status"))
    }

    /// A ready heartbeat and a new-error flash need frames; the rest is a still
    /// trace. Reduce Motion keeps the fade but at a fraction of the rate.
    private var animates: Bool {
        reduceMotion || phase == .ready || load.errorPulse
    }

    private var frameInterval: Double {
        reduceMotion ? 1.0 / 12 : 1.0 / 60
    }

    // MARK: Waveform

    /// One PQRST complex on 0...1.
    private func sample(_ p: Double) -> Double {
        let x = p < 0 ? p + 1 : p
        let P = bump(x, 0.16, 0.030) * 0.16
        let Q = bump(x, 0.295, 0.007) * -0.14
        let R = bump(x, 0.310, 0.007) * 1.00
        let S = bump(x, 0.330, 0.009) * -0.26
        let T = bump(x, 0.520, 0.045) * 0.30
        return P + Q + R + S + T
    }

    private func bump(_ x: Double, _ center: Double, _ width: Double) -> Double {
        let d = (x - center) / width
        return exp(-d * d)
    }

    private var traceColor: Color {
        switch phase {
        case .ready:       return theme.greenDot
        case .inactive:    return theme.amberDot
        case .unreachable: return theme.redDot
        }
    }

    private var beatsOnScreen: Double {
        phase == .ready ? 3.0 : 4.0
    }

    /// A failed connection breaks the trace instead of drawing a full complex.
    private var broken: Bool {
        if case .unreachable = phase { return true }
        return false
    }

    // MARK: Drawing

    private func draw(_ context: inout GraphicsContext, size: CGSize, time: TimeInterval) {
        drawGrid(&context, size: size)

        let midY = size.height * 0.52
        let amplitude = size.height * 0.34 * load.amplitude
        let inset: CGFloat = 6
        let width = size.width - inset * 2
        guard width > 0 else { return }

        let color = traceColor
        let opacity = traceOpacity(time)

        var trace = Path()
        var started = false
        let step: CGFloat = 1.5
        var x = inset
        while x <= inset + width {
            let u = Double((x - inset) / width)
            var value = sample(scrollPhase(u, time: time))

            if broken && u > 0.62 && u < 0.70 {
                value = 0
            }

            let y = midY - CGFloat(value) * amplitude
            if started {
                trace.addLine(to: CGPoint(x: x, y: y))
            } else {
                trace.move(to: CGPoint(x: x, y: y))
                started = true
            }
            x += step
        }

        if phase == .ready {
            var glow = context
            glow.addFilter(.blur(radius: 6))
            glow.stroke(trace, with: .color(color.opacity(0.45)), lineWidth: 3)
        }

        context.stroke(trace, with: .color(color.opacity(opacity)), lineWidth: 2)

        // A new server error flashes the trace red once; the steady state
        // keeps the state color.
        if load.errorPulse {
            var alarm = context
            alarm.addFilter(.blur(radius: 3))
            alarm.stroke(trace, with: .color(.red.opacity(0.85)), lineWidth: 2.5)
            context.stroke(trace, with: .color(.red.opacity(0.6)), lineWidth: 1.5)
        }

        if let last = trace.currentPoint {
            context.fill(
                Path(ellipseIn: CGRect(x: last.x - 3, y: last.y - 3, width: 6, height: 6)),
                with: .color(color.opacity(opacity))
            )
        }
    }

    /// Reduce Motion holds the trace still and pulses its opacity instead.
    private func traceOpacity(_ time: TimeInterval) -> Double {
        if reduceMotion {
            return 0.55 + 0.35 * (0.5 + 0.5 * sin(time * 1.8))
        }
        switch phase {
        case .ready:       return 0.95
        case .inactive:    return 0.55
        case .unreachable: return 0.85
        }
    }

    private func scrollPhase(_ u: Double, time: TimeInterval) -> Double {
        guard !reduceMotion else {
            let fixed = u * beatsOnScreen
            return fixed - floor(fixed)
        }
        let raw = time / load.period - u * beatsOnScreen
        return raw - floor(raw)
    }

    private func drawGrid(_ context: inout GraphicsContext, size: CGSize) {
        let minor: CGFloat = 8
        let major: CGFloat = 40
        let minorColor = Color.secondary.opacity(0.06)
        let majorColor = Color.secondary.opacity(0.12)

        var x: CGFloat = 0
        while x <= size.width {
            var line = Path()
            line.move(to: CGPoint(x: x, y: 0))
            line.addLine(to: CGPoint(x: x, y: size.height))
            let isMajor = x.truncatingRemainder(dividingBy: major) < 0.5
            context.stroke(line, with: .color(isMajor ? majorColor : minorColor), lineWidth: isMajor ? 0.8 : 0.4)
            x += minor
        }

        var y: CGFloat = 0
        while y <= size.height {
            var line = Path()
            line.move(to: CGPoint(x: 0, y: y))
            line.addLine(to: CGPoint(x: size.width, y: y))
            let isMajor = y.truncatingRemainder(dividingBy: major) < 0.5
            context.stroke(line, with: .color(isMajor ? majorColor : minorColor), lineWidth: isMajor ? 0.8 : 0.4)
            y += minor
        }
    }
}

// MARK: - Screen state

/// Three states the detector can report: the steering hooks are live, the
/// server is up but steering is not loaded, or the status call itself failed.
enum SteeringPhase: Equatable, Sendable {
    case ready
    case inactive(String)
    case unreachable(String)

    var label: String {
        switch self {
        case .ready:
            return String(localized: "steering.phase.ready",
                          defaultValue: "Ready",
                          comment: "Detector status: steering is loaded and profiles are ready")
        case .inactive:
            return String(localized: "steering.phase.inactive",
                          defaultValue: "Not Loaded",
                          comment: "Detector status: the server has not loaded steering")
        case .unreachable:
            return String(localized: "steering.phase.unreachable",
                          defaultValue: "Connection Failed",
                          comment: "Detector status: the status endpoint could not be reached")
        }
    }

    var detail: String {
        switch self {
        case .ready:
            return String(localized: "steering.phase.ready.detail",
                          defaultValue: "Steering hooks installed and at least one profile is ready.",
                          comment: "Detector detail when steering is ready")
        case .inactive(let reason), .unreachable(let reason):
            return reason
        }
    }
}

/// Heart rate inputs for the waveform. `period` is one beat in seconds,
/// `amplitude` scales the PQRST complex, `errorPulse` flashes a new error.
struct SteeringLoad: Equatable, Sendable {
    var period: Double = 1.6
    var amplitude: Double = 1.0
    var errorPulse: Bool = false
}

@MainActor
@Observable
final class SteeringScreenVM {
    private(set) var enabled = false
    private(set) var baseModel: String?
    private(set) var modelOptions: [String] = []
    private(set) var restartRequired = false
    private(set) var phase: SteeringPhase = .inactive(
        String(localized: "steering.phase.waiting",
               defaultValue: "Waiting for the first status sample.",
               comment: "Detector detail before the first poll returns")
    )
    private(set) var status: SteeringStatusDTO?
    private(set) var requestsPerMinute: Double = 0
    private(set) var errorPulse = false
    var lastError: String?

    @ObservationIgnored private var lastSample: (time: Date, requests: Int)?
    @ObservationIgnored private var lastErrorCount = 0
    @ObservationIgnored private var errorPulseTask: Task<Void, Never>?

    /// Models the alias may point at: the server's list minus the aliases
    /// themselves, which /v1/models also contains.
    var baseModelOptions: [String] {
        // Both sources: the folder catches a rename before the server reloads,
        // and the status payload catches profiles the folder listing missed.
        let onDisk = profileAliases()
        let reported = Set((status?.aliases ?? [:]).keys)
        let excluded = onDisk.union(reported)
        let kept = modelOptions.filter { !excluded.contains($0) }
        trace("models=\(modelOptions.count) disk=\(onDisk.sorted()) status=\(reported.sorted()) kept=\(kept)")
        return kept.sorted { rank($0) < rank($1) }
    }

    /// Plain-text trace next to the profiles, so the state can be inspected
    /// without a logging pipeline.
    private func trace(_ message: String) {
        let dir = profilesDir.deletingLastPathComponent().appending(path: "logs")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appending(path: "ui.log")
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }

    private func profileAliases() -> Set<String> {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: profilesDir.path)) ?? []
        return Set(
            files.filter { $0.hasSuffix(".json") }
                .map { ($0 as NSString).deletingPathExtension }
        )
    }

    /// Lower is better: an original DeepSeek checkpoint, then a weakened one,
    /// then anything else. Abliterated checkpoints answer nearly the same with
    /// and without steering, so they are the wrong default.
    private func rank(_ id: String) -> Int {
        let isDeepseek = id.localizedCaseInsensitiveContains("deepseek")
        let weakened = ["abliterated", "uncensored", "obliterated"]
            .contains { id.lowercased().contains($0) }
        if isDeepseek && !weakened { return 0 }
        return isDeepseek ? 1 : 2
    }

    func label(for id: String) -> String {
        if id == recommendedBaseModel { return id + " · " + String(localized: "steering.base_model.recommended", defaultValue: "Recommended", comment: "Suffix on the suggested base model") }
        let weakened = ["abliterated", "uncensored", "obliterated"].contains { id.lowercased().contains($0) }
        if weakened { return id + " · " + String(localized: "steering.base_model.weakened", defaultValue: "abliterated", comment: "Suffix on a checkpoint that was already abliterated") }
        return id
    }

    var recommendedBaseModel: String? {
        baseModelOptions.min { rank($0) < rank($1) }
    }

    /// What the server should target: the saved choice, else the recommendation.
    var effectiveBaseModel: String? {
        baseModel ?? recommendedBaseModel
    }

    var requests: Int { status?.stats?["requests"] ?? 0 }
    var steeredForwards: Int { status?.stats?["steered_forwards"] ?? 0 }

    var aliasSummary: String {
        guard let status else { return "—" }
        let ready = status.readyAliases
        return ready.isEmpty
            ? String(localized: "steering.metrics.none",
                     defaultValue: "None",
                     comment: "Value shown when no steering alias is ready")
            : ready.joined(separator: ", ")
    }

    /// Idle (no requests) keeps a calm 1.6 s heartbeat; a busy server (60
    /// requests per minute) beats every 0.45 s.
    var load: SteeringLoad {
        let busy = min(1, max(0, requestsPerMinute / 60))
        return SteeringLoad(
            period: 1.6 - (1.6 - 0.45) * busy,
            amplitude: 0.9 + 0.25 * busy,
            errorPulse: errorPulse
        )
    }

    func run(services: AppServices) async {
        await loadEnabled(services: services)
        await loadModels(config: services.config)
        while !Task.isCancelled {
            await refresh(services: services)
            try? await Task.sleep(for: .seconds(2))
        }
    }

    func refresh(services: AppServices) async {
        do {
            let next = try await Self.fetchStatus(config: services.config)
            apply(next)
        } catch SteeringStatusError.notLoaded {
            // The middleware is absent: the server is running stock oMLX.
            status = nil
            requestsPerMinute = 0
            lastSample = nil
            lastErrorCount = 0
            phase = .inactive(String(localized: "steering.phase.disabled",
                                     defaultValue: "The server has not loaded steering. Turn it on above, then restart the server.",
                                     comment: "Detector detail when the steering middleware is not installed"))
        } catch {
            status = nil
            requestsPerMinute = 0
            lastSample = nil
            lastErrorCount = 0
            phase = .unreachable(error.omlxDescription)
        }
    }

    /// Where the profile files live, resolved the way the server does.
    private(set) var profilesDir: URL = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "omlx-ecg-data/profiles")

    private(set) var aliasToRename: String?

    /// Rename a profile's alias. The file name and the `alias` field must agree,
    /// so both change together; the server picks it up on the next start.
    func renameAlias(_ old: String, to new: String) throws {
        let name = new.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains("/"), !name.contains(":") else {
            throw AliasError.invalid
        }
        guard name != old else { return }
        let source = profilesDir.appending(path: "\(old).json")
        let target = profilesDir.appending(path: "\(name).json")
        guard !FileManager.default.fileExists(atPath: target.path) else {
            throw AliasError.exists
        }
        var object = try JSONSerialization.jsonObject(with: Data(contentsOf: source)) as? [String: Any] ?? [:]
        object["alias"] = name
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: target)
        // Leaving the old file behind would expose two aliases for one profile.
        try FileManager.default.removeItem(at: source)
        trace("renamed \(old) -> \(name) in \(profilesDir.path); files=\((try? FileManager.default.contentsOfDirectory(atPath: profilesDir.path)) ?? [])")
        restartRequired = true
        lastError = nil
    }

    enum AliasError: LocalizedError {
        case invalid
        case exists

        var errorDescription: String? {
            switch self {
            case .invalid: return String(localized: "steering.alias.invalid",
                                        defaultValue: "Alias cannot be empty or contain / or :.",
                                        comment: "Alias rename validation")
            case .exists: return String(localized: "steering.alias.exists",
                                       defaultValue: "A profile with that name already exists.",
                                       comment: "Alias rename conflict")
            }
        }
    }

    func setBaseModel(_ next: String?, client: OMLXClient) async {
        do {
            _ = try await client.updateGlobalSettings(
                GlobalSettingsPatch(
                    steering: GlobalSettingsDTO.SteeringSettings(baseModel: next)
                )
            )
            baseModel = next
            restartRequired = true
            lastError = nil
        } catch {
            lastError = error.omlxDescription
        }
    }

    func setEnabled(_ next: Bool, client: OMLXClient) async {
        do {
            _ = try await client.updateGlobalSettings(
                GlobalSettingsPatch(
                    steering: GlobalSettingsDTO.SteeringSettings(enabled: next)
                )
            )
            enabled = next
            restartRequired = true
            lastError = nil
        } catch {
            // The binding reads `enabled`, so a failed save snaps the switch back.
            lastError = error.omlxDescription
        }
    }

    func restartServer(services: AppServices) async {
        do {
            try await services.restartServer()
        } catch {
            lastError = error.omlxDescription
            return
        }
        restartRequired = false
        await loadEnabled(services: services)
        await refresh(services: services)
    }

    /// The server reports the saved switch; the file is only the fallback for
    /// a stopped server, where there is no settings endpoint to ask.
    private static func legacyProfilesDir() -> URL? {
        let old = FileManager.default.homeDirectoryForCurrentUser.appending(path: "omlx-steer-data/profiles")
        if FileManager.default.fileExists(atPath: old.path) { return old }
        let current = FileManager.default.homeDirectoryForCurrentUser.appending(path: "omlx-ecg-data/profiles")
        return FileManager.default.fileExists(atPath: current.path) ? current : nil
    }

    /// Base model ids the server currently offers, for the alias target picker.
    private func loadModels(config: AppConfig) async {
        guard let url = AppConfig.httpURL(
            host: config.host, port: config.port, path: "/v1/models"
        ) else { return }
        var request = URLRequest(url: url, timeoutInterval: 5)
        if let key = config.apiKey, !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = object["data"] as? [[String: Any]]
        else { return }
        modelOptions = list.compactMap { $0["id"] as? String }.sorted()
    }

    private func loadEnabled(services: AppServices) async {
        do {
            let settings = try await services.client.getGlobalSettings()
            enabled = settings.steering?.enabled ?? false
            baseModel = settings.steering?.baseModel
            if let dir = settings.steering?.profilesDir, !dir.isEmpty {
                profilesDir = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath)
            } else if let legacy = Self.legacyProfilesDir() {
                profilesDir = legacy
            }
        } catch {
            do {
                enabled = try AppConfig.steeringEnabled(basePath: services.config.basePath)
            } catch {
                lastError = error.omlxDescription
            }
        }
    }

    // MARK: - Internals

    private func apply(_ next: SteeringStatusDTO) {
        let now = Date()
        if let last = lastSample {
            let seconds = now.timeIntervalSince(last.time)
            if seconds >= 0.5 {
                let requests = max(0, next.requests - last.requests)
                requestsPerMinute = Double(requests) / seconds * 60
            }
        }
        lastSample = (now, next.requests)

        let errors = next.stats?["errors"] ?? 0
        if errors > lastErrorCount { pulseError() }
        lastErrorCount = errors

        status = next
        phase = Self.phase(for: next)
    }

    private func pulseError() {
        errorPulse = true
        errorPulseTask?.cancel()
        errorPulseTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            self?.errorPulse = false
        }
    }

    private static func phase(for status: SteeringStatusDTO) -> SteeringPhase {
        if let failed = status.failed, !failed.isEmpty {
            let first = failed.sorted { $0.key < $1.key }[0]
            return .inactive("\(first.key): \(first.value)")
        }
        if (status.patched ?? []).isEmpty {
            return .inactive(String(localized: "steering.phase.no_modules",
                                    defaultValue: "No modules patched yet. Load a model and restart the server.",
                                    comment: "Detector detail when the steering hooks patched nothing"))
        }
        if status.readyAliases.isEmpty {
            if let kind = status.reasonKind, kind == "no_profiles" {
                let template = String(localized: "steering.reason.no_profiles",
                                      defaultValue: "No profiles in %@.",
                                      comment: "Detector detail when the profiles folder is empty; placeholder is the folder")
                return .inactive(template.replacingOccurrences(of: "%@", with: status.reasonParam ?? ""))
            }
            if let reason = status.reason, !reason.isEmpty {
                return .inactive(reason)
            }
            return .inactive(String(localized: "steering.phase.no_profiles",
                                    defaultValue: "No profile is ready. Check the steering profiles folder.",
                                    comment: "Detector detail when no steering profile is ready"))
        }
        return .ready
    }

    private static func fetchStatus(config: AppConfig) async throws -> SteeringStatusDTO {
        guard let url = AppConfig.httpURL(
            host: config.host, port: config.port, path: "/v1/omlx-ecg/status"
        ) else {
            throw OMLXClientError.invalidURL
        }
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let key = config.apiKey, !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw OMLXClientError.invalidResponse
        }
        // The route only exists while the middleware is installed.
        if http.statusCode == 404 { throw SteeringStatusError.notLoaded }
        guard 200..<300 ~= http.statusCode else {
            throw OMLXClientError.http(status: http.statusCode, body: String(data: data, encoding: .utf8))
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(SteeringStatusDTO.self, from: data)
    }
}

private enum SteeringStatusError: Error {
    case notLoaded
}

#Preview("Steering ECG") {
    VStack(spacing: 18) {
        SteeringECG(phase: .ready)
        SteeringECG(phase: .inactive("No profile is ready."))
        SteeringECG(phase: .unreachable("Connection refused"))
    }
    .padding()
    .frame(width: 620)
    .omlxThemed()
}
