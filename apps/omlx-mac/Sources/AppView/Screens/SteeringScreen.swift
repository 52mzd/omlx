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

import Combine
import SwiftUI

struct SteeringScreen: View {
    @Environment(AppServices.self) private var services
    @Environment(\.scenePhase) private var scenePhase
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
        .onAppear { vm.startClock() }
        .onDisappear { vm.stopClock() }
        // Hidden app: stop polling. The server keeps counting either way, so
        // nothing is lost while the page is out of sight.
        .onChange(of: scenePhase) { _, phase in
            vm.paused = phase != .active
        }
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
                   defaultValue: "Model ECG",
                   comment: "Section header for the steering on/off switch"),
            subtitle: String(localized: "steering.section.subtitle",
                             defaultValue: "Serves behaviour variants of one loaded model through steering profiles.",
                             comment: "Subtitle for the steering on/off section")
        )

        ListGroup {
            Row(
                label: String(localized: "steering.toggle.label",
                              defaultValue: "Enable Model ECG",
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
    @State private var editingTarget: String?
    @State private var selectedAlias: String?

    /// The profile the alias row edits. With several profiles the menu picks
    /// one; a name that left the disk falls back to the first.
    private var targetAlias: String? {
        let names = vm.diskAliases
        if let selectedAlias, names.contains(selectedAlias) { return selectedAlias }
        return names.first
    }

    /// The row says which model the server really serves the alias with.
    private var baseModelHint: String {
        let hint = String(localized: "steering.base_model.hint",
                          defaultValue: "The server suggests one; pick a different checkpoint to override it.",
                          comment: "Sublabel for the alias target picker")
        guard vm.savedBaseModel == nil,
              let alias = targetAlias,
              let model = SteeringScreenVM.effectiveBaseModel(status: vm.status, alias: alias)
        else { return hint }
        let template = String(localized: "steering.base_model.following",
                              defaultValue: "Follows the profile: %@",
                              comment: "Alias target sublabel when no override is saved; placeholder is the model the profile names")
        return template.replacingOccurrences(of: "%@", with: model)
    }

    var body: some View {
        SectionHeader(
            String(localized: "steering.base_model.title",
                   defaultValue: "Base Model",
                   comment: "Section header for the alias target picker"),
            subtitle: String(localized: "steering.base_model.subtitle",
                             defaultValue: "Which loaded checkpoint the alias stands for. Pick the model you actually serve, or the steering lands on the wrong one.",
                             comment: "Subtitle for the alias target picker")
        )

        ListGroup {
            Row(
                label: String(localized: "steering.base_model.label",
                              defaultValue: "Target Model",
                              comment: "Row label for the alias target picker"),
                sublabel: baseModelHint,
                isLast: true
            ) {
                Picker("", selection: Binding(
                    get: { vm.savedBaseModel ?? vm.baseModelChoices.first ?? "" },
                    set: { next in
                        guard !next.isEmpty else { return }
                        Task { await vm.setBaseModel(next, client: services.client) }
                    }
                )) {
                    ForEach(vm.baseModelChoices, id: \.self) { id in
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
                    if let target = editingTarget {
                        TextField("", text: $draftAlias)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 220)
                        Button(String(localized: "steering.alias.save",
                                      defaultValue: "Save",
                                      comment: "Button that commits the new alias")) {
                            save(target)
                        }
                        .buttonStyle(.omlx(.normal, size: .small))
                    } else {
                        aliasName
                        Button(String(localized: "steering.alias.edit",
                                      defaultValue: "Edit",
                                      comment: "Button that unlocks the alias field")) {
                            guard let target = targetAlias else { return }
                            selectedAlias = target
                            draftAlias = target
                            editingTarget = target
                        }
                        .buttonStyle(.omlx(.normal, size: .small))
                        .disabled(targetAlias == nil)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var aliasName: some View {
        if let target = targetAlias {
            if vm.diskAliases.count > 1 {
                Menu(target) {
                    ForEach(vm.diskAliases, id: \.self) { name in
                        Button(name) { selectedAlias = name }
                    }
                }
                .foregroundStyle(theme.textSecondary)
                .frame(width: 220, alignment: .leading)
            } else {
                Text(target)
                    .foregroundStyle(theme.textSecondary)
                    .frame(width: 220, alignment: .leading)
            }
        } else {
            Text(String(localized: "steering.alias.none",
                        defaultValue: "No profiles",
                        comment: "Alias value when the profiles folder holds no profile"))
                .foregroundStyle(theme.textSecondary)
                .frame(width: 220, alignment: .leading)
        }
    }

    private func save(_ target: String) {
        do {
            try vm.renameAlias(target, to: draftAlias)
            selectedAlias = draftAlias
            editingTarget = nil
        } catch {
            vm.lastError = error.localizedDescription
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
    @Environment(AppServices.self) private var services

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
                isLast: false
            )
            MetricRow(
                label: String(localized: "steering.metrics.reach",
                              defaultValue: "Projection Points (per forward)",
                              comment: "Row label for how many layers the projection actually touches"),
                value: vm.reachSummary,
                isLast: false
            )
            MetricRow(
                label: String(localized: "steering.metrics.alias_generated",
                              defaultValue: "Tokens Generated (this model)",
                              comment: "Row label for tokens generated through the served alias"),
                value: vm.aliasGeneratedTokens.formatted(),
                isLast: false
            )
            MetricRow(
                label: String(localized: "steering.metrics.alias_prompt",
                              defaultValue: "Prompt Tokens (this model)",
                              comment: "Row label for prompt tokens consumed by the served alias"),
                value: vm.aliasPromptTokens.formatted(),
                isLast: false
            )
            MetricRow(
                label: String(localized: "steering.metrics.window",
                              defaultValue: "Counting Since",
                              comment: "Row label for when the current counting window opened"),
                value: vm.windowLabel,
                isLast: true
            )

            HStack {
                Spacer()
                Button(String(localized: "steering.metrics.clear",
                              defaultValue: "Clear Counters",
                              comment: "Button that resets the server's counters")) {
                    Task { await vm.clearCounters(config: services.config) }
                }
                .buttonStyle(.omlx(.normal, size: .small))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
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
                             defaultValue: "The trace shifts with the projection strength and the token flow.",
                             comment: "Subtitle for the steering ECG waveform")
        )

        ListGroup {
            FreeRow(isLast: true, verticalPadding: 12) {
                SteeringECG(phase: vm.phase, load: vm.load, clock: vm.clock)
            }
        }
    }
}

/// The PQRST shape as pure functions, so a test can compare one beat with the
/// next without a view, a clock or a Canvas.
enum SteeringECGShape {
    /// Live intensity for one frame.
    ///
    /// Computed from the draw clock rather than the last poll: a value updated
    /// every two seconds stepped the amplitude in jumps of a third of its range.
    static func intensity(
        target: Double,
        from: Double,
        changedAt: TimeInterval,
        at time: TimeInterval,
        lastForwardAt: TimeInterval
    ) -> Double {
        // A level change eases over about a second; without this the trace jumped
        // whenever the reach level moved between polls.
        let span: Double = 2.0
        let dt = time - changedAt
        // dt <= 0 means the change has not started yet; treating that as "done"
        // snapped the first frame to the new level.
        let k: Double = dt <= 0 ? 0 : (dt >= span ? 1 : dt / span)
        let smoothed = from + (target - from) * (k * k * (3 - 2 * k))

        // No forward yet, or the app just started: hold the smoothed target.
        guard lastForwardAt > 0 else { return smoothed }
        let idle = time - lastForwardAt
        let alive = idle > 2.0 ? exp(-(idle - 2.0) / 5.0) : 1.0
        let settled = smoothed * alive
        // The wander scales with the level: a quiet filter should not swing as
        // widely as a busy one, and a fixed amplitude made a low level look
        // almost as lively as a high one.
        let wanderAmp = 0.12 * smoothed
        let wander = (sin(time * 0.21) * 0.58 + sin(time * 0.53 + 2.1) * 0.42)
            * wanderAmp * alive
        // The floor tracks the level rather than sitting at a fixed 0.18: a fixed
        // floor held a quiet filter at 78% of its own strength after work stopped.
        let floor = smoothed * 0.22
        return min(1.0, max(floor, settled + wander))
    }

    /// One PQRST complex on 0...1.
    ///
    /// A real trace is never twice the same: the beat drifts left and right, the
    /// T wave grows with the work being done, and a busy trace carries a fine
    /// tremor. The shape here follows the load so the waveform reads as a
    /// measurement rather than a looping animation.
    static func sample(
        phase: Double,
        strength: Double,
        beatPhase: Double,
        tokenLoad: Double
    ) -> Double {
        let x = phase < 0 ? phase + 1 : phase
        let loadFactor = min(max(tokenLoad, 0), 1)

        // Every beat differs a little, the way breathing shifts both the timing
        // and the amplitude of a real trace. All of it comes from the beat's own
        // phase, so the chain stays continuous while no two complexes match.
        // Ratios chosen so the pattern takes about a thousand beats to repeat;
        // with small-integer ratios it repeated every ten and the screen looped.
        let drift = sin(beatPhase * 0.618) * 0.012 * (0.4 + strength)
        // Large enough to see: at five percent the eye reads every complex as
        // identical and the trace looks like a loop.
        let rScale = 1.0 + sin(beatPhase * 1.414 + 0.6) * 0.18
            + sin(beatPhase * 0.318 + 0.2) * 0.10
        let widthScale = 1.0 + sin(beatPhase * 0.707 + 2.2) * 0.32
        let tScale = 1.0 + sin(beatPhase * 1.732 + 1.4) * 0.42
            + sin(beatPhase * 0.271 + 1.9) * 0.18

        let P = bump(x, 0.16 + drift, 0.030 * widthScale) * 0.16
        let Q = bump(x, 0.295 + drift, 0.007 * widthScale) * -0.14
        let R = bump(x, 0.310 + drift, (0.007 + loadFactor * 0.002) * widthScale)
            * (1.0 + loadFactor * 0.06) * rScale
        let S = bump(x, 0.330 + drift, 0.009 * widthScale) * -0.26
        // Repolarisation grows and widens as more tokens flow.
        let T = bump(x, 0.520 + drift, (0.040 + loadFactor * 0.012) * widthScale)
            * (0.20 + loadFactor * 0.07) * tScale
        return P + Q + R + S + T
    }

    private static func bump(_ x: Double, _ center: Double, _ width: Double) -> Double {
        let d = (x - center) / width
        return exp(-d * d)
    }
}

/// A scrolling PQRST trace. The color carries the state; the load sets the
/// amplitude and how much each beat differs from the last.
private struct SteeringECG: View {
    let phase: SteeringPhase
    var load = SteeringLoad()
    var clock: TimeInterval = 0

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.omlxTheme) private var theme
    /// Created once. A computed publisher is rebuilt on every body evaluation,
    /// which resets the subscription and leaves onReceive never firing.

    var body: some View {
        // A Timer rather than TimelineView: the timeline schedule stopped firing
        // here once nothing else in the view changed, which froze the trace while
        // the rest of the panel kept updating.
        Canvas { context, size in
            draw(&context, size: size, time: clock)
        }
        .frame(height: 160)

        .accessibilityLabel(String(localized: "steering.waveform.accessibility",
                                   defaultValue: "Model ECG: \(phase.label)",
                                   comment: "Accessibility label for the model ECG waveform; placeholder is the status"))
    }

    /// A ready heartbeat and a new-error flash need frames; the rest is a still
    /// trace. Reduce Motion keeps the fade but at a fraction of the rate.
    private var animates: Bool {
        // A hidden or background window draws nothing; only a visible ready
        // trace earns 60 fps.
        guard scenePhase == .active else { return false }
        return reduceMotion || phase == .ready || load.errorPulse
    }

    /// A paused timeline is not guaranteed to draw at all, which left the
    /// section blank whenever the detector was not ready. It always runs; an
    /// inactive trace simply redraws slowly.
    private var frameInterval: Double {
        if reduceMotion { return 1.0 / 12 }
        return animates ? 1.0 / 60 : 1.0 / 6
    }

    // MARK: Waveform

    /// Breathing: a slow wander of the whole baseline.
    private func baselineDrift(at time: Double, strength: Double) -> Double {
        let gain = 0.35 + strength * 1.2
        return (sin(time * 0.9) * 0.012 + sin(time * 0.37 + 1.1) * 0.008) * gain
    }

    /// How much of the error flash is left, fading over about two seconds.
    private func errorDecay(at time: TimeInterval) -> Double {
        let dt = time - load.errorAt
        guard dt >= 0, dt < 2.2 else { return 0 }
        return exp(-dt / 0.7)
    }

    /// Always present, the way a real electrode is never perfectly quiet.
    private func sensorNoise(at time: Double) -> Double {
        sin(time * 37.3) * 0.004 + sin(time * 61.7 + 2.1) * 0.003
    }

    private func tokenTremor(at time: Double, strength: Double) -> Double {
        let amount = min(max(load.tokenLoad, 0), 1)
        guard amount > 0.01 else { return 0 }
        // A working filter shakes harder than one that covers no layer: the
        // same traffic is amplified by how much of the model is actually steered.
        let reach = min(max(strength, 0), 1)
        let gain = 0.010 * (0.35 + 2.2 * reach)
        let high = sin(time * 91) * 0.55 + sin(time * 137 + 0.7) * 0.45
        let fast = sin(time * 233) * 0.25 * reach
        return (high + fast) * gain * amount
    }

    private var traceColor: Color {
        switch phase {
        case .ready:       return theme.greenDot
        case .inactive:    return theme.amberDot
        case .unreachable: return theme.redDot
        }
    }

    /// Three and a half complexes across the width: enough to read the rhythm,
    /// few enough that the paper does not scroll like a flicker.
    private var beatsOnScreen: Double { 3.5 }

    /// A failed connection breaks the trace instead of drawing a full complex.
    private var broken: Bool {
        if case .unreachable = phase { return true }
        return false
    }

    // MARK: Drawing

    private func draw(_ context: inout GraphicsContext, size: CGSize, time: TimeInterval) {
        drawGrid(&context, size: size)

        let strength = SteeringECGShape.intensity(
            target: load.targetIntensity,
            from: load.intensityFrom,
            changedAt: load.intensityChangedAt,
            at: time,
            lastForwardAt: load.lastForwardAt
        )
        // The baseline wanders, so the mid line is time-dependent rather than fixed.
        let midY = size.height * (0.52 + baselineDrift(at: time, strength: strength))
        let amplitude = size.height * 0.34 * (0.7 + 1.15 * strength + 0.15 * load.tokenLoad)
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
            // Beat index, not wall time: neighbouring complexes sit at different
            // positions, and time alone gave every one of them the same phase,
            // so the screen drew a single complex repeated across its width.
            let beatPhase = (time / load.period - u * beatsOnScreen) * 2 * Double.pi
            var value = SteeringECGShape.sample(
                phase: scrollPhase(u, time: time),
                strength: strength,
                beatPhase: beatPhase,
                tokenLoad: load.tokenLoad
            )
            value += sensorNoise(at: time)
            value += tokenTremor(at: time * 3 + Double(u) * 17, strength: strength)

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
        // The flash fades on its own over a couple of seconds instead of
        // vanishing when a timer fires.
        let alarm = errorDecay(at: time)
        if alarm > 0.01 {
            var glow = context
            glow.addFilter(.blur(radius: 3))
            glow.stroke(trace, with: .color(.red.opacity(0.85 * alarm)), lineWidth: 2.5)
            context.stroke(trace, with: .color(.red.opacity(0.6 * alarm)), lineWidth: 1.5)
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
        // The period is constant, so this advances at a steady rate with no
        // step when the load changes; the load shows in amplitude and tremor.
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

/// Inputs the waveform needs from the view model. The live amplitude is
/// derived per frame in `draw`, not carried here.
struct SteeringLoad: Equatable, Sendable {
    var period: Double = 1.2
    var errorPulse: Bool = false
    /// 0...1, how fast tokens are arriving. Widens the T wave and adds the
    /// fine tremor a busy trace has.
    var tokenLoad: Double = 0
    /// When a forward last ran; the trace settles after this goes stale.
    var lastForwardAt: TimeInterval = 0
    /// The strength this session should sit at; the live value eases and decays
    /// from it.
    var targetIntensity: Double = 0
    /// Where the intensity came from and when, so a change eases in over roughly
    /// a second instead of snapping between polls.
    var intensityFrom: Double = 0
    var intensityChangedAt: TimeInterval = 0
    /// When the last server error arrived; the flash decays from there.
    var errorAt: TimeInterval = 0
}

@MainActor
@Observable
final class SteeringScreenVM {
    private(set) var enabled = false
    /// The target the server has saved; nil means the alias follows the
    /// profile's own `base_model`.
    private(set) var savedBaseModel: String?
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

    @ObservationIgnored private var lastSample: (time: Date, requests: Int, tokens: Int)?
    /// The window the counters describe; cleared on reset.
    var startedAt: Date? {
        guard let stamp = status?.startedAt, stamp > 0 else { return nil }
        return Date(timeIntervalSince1970: stamp)
    }

    /// Set while the app is hidden: the runner keeps the window but stops
    /// polling, and the counters live on in the server either way.
    var paused = false

    /// How long the current counting window has been open.
    var windowLabel: String {
        guard let startedAt else { return "—" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter.localizedString(for: startedAt, relativeTo: Date())
    }

    /// Ask the server to drop its counters and restart the window.
    func clearCounters(config: AppConfig) async {
        guard let url = AppConfig.httpURL(
            host: config.host, port: config.port, path: "/v1/omlx-ecg/reset"
        ) else { return }
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.httpMethod = "POST"
        if let key = config.apiKey, !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        _ = try? await URLSession.shared.data(for: request)
        // The next poll brings the zeroed counters back.
        lastSample = nil
        tokensPerSecond = 0
    }

    /// Tokens per second through the served alias, for the waveform.
    private(set) var tokensPerSecond: Double = 0
    /// Drives the trace. Lives here, not in the view: a Timer closure captures a
    /// copy of a struct view, so writing its @State does nothing.
    private(set) var clock: TimeInterval = 0
    @ObservationIgnored private var clockTimer: Timer?

    /// Previous intensity and when it last changed, for the easing.
    private var intensityFrom: Double = 0
    private var intensityChangedAt: TimeInterval = 0
    /// Last value handed to the view, so a change knows what it came from.
    private var currentIntensity: Double = 0
    /// When a forward last actually ran, so an idle trace can settle down.
    private var lastForwardAt: TimeInterval = 0
    private var lastForwardCount: Int = 0
    private var errorAt: TimeInterval = 0
    @ObservationIgnored private var lastErrorCount = 0
    @ObservationIgnored private var errorPulseTask: Task<Void, Never>?
    /// Profile names listed from `profilesDir`, keyed by that folder.
    @ObservationIgnored private var aliasCache: (dir: String, names: Set<String>)?

    /// Models the alias may point at: the server's list minus the aliases
    /// themselves, which /v1/models also contains.
    var baseModelOptions: [String] {
        // Both sources: the folder catches a rename before the server reloads,
        // and the status payload catches profiles the folder listing missed.
        let onDisk = profileAliases()
        let reported = Set((status?.aliases ?? [:]).keys)
        return Self.baseModelOptions(models: modelOptions, aliases: onDisk.union(reported))
    }

    static func baseModelOptions(models: [String], aliases: Set<String>) -> [String] {
        models
            .filter { !aliases.contains($0) }
            .sorted { rank($0) < rank($1) }
    }

    /// Picker rows: the choices above, plus the saved target when the server
    /// no longer lists that model. The saved value must stay visible.
    var baseModelChoices: [String] {
        Self.baseModelChoices(options: baseModelOptions, saved: savedBaseModel)
    }

    static func baseModelChoices(options: [String], saved: String?) -> [String] {
        var ids = options
        if let saved, !ids.contains(saved) { ids.insert(saved, at: 0) }
        return ids
    }

    /// Every alias a profile file defines, ready or not. The alias row edits a
    /// file rather than a loaded model, so the names exist before a model does.
    var diskAliases: [String] {
        profileAliases().sorted()
    }

    /// Listed once per folder and kept, so a render between polls does no file
    /// I/O. The status poll and a rename clear it.
    private func profileAliases() -> Set<String> {
        if let cache = aliasCache, cache.dir == profilesDir.path { return cache.names }
        let files = (try? FileManager.default.contentsOfDirectory(atPath: profilesDir.path)) ?? []
        let names = Set(
            files.filter { $0.hasSuffix(".json") }
                .map { ($0 as NSString).deletingPathExtension }
        )
        aliasCache = (profilesDir.path, names)
        return names
    }

    /// Lower is better: an original DeepSeek checkpoint, then a weakened one,
    /// then anything else. Abliterated checkpoints answer nearly the same with
    /// and without steering, so they are the wrong default.
    static func rank(_ id: String) -> Int {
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
        baseModelOptions.min { Self.rank($0) < Self.rank($1) }
    }

    /// The model the running server serves `alias` with, read from the status
    /// payload: the saved override when there is one, else the profile's own
    /// `base_model`. The recommendation above is only a guess about what it
    /// should be.
    static func effectiveBaseModel(status: SteeringStatusDTO?, alias: String?) -> String? {
        guard let alias else { return nil }
        return status?.aliases?[alias]?.baseModel
    }

    var requests: Int { status?.stats?["requests"] ?? 0 }
    var steeredForwards: Int { status?.stats?["steered_forwards"] ?? 0 }
    var layersProjected: Int { status?.stats?["layers_projected"] ?? 0 }

    /// Three states, not a gradient: nothing steered draws a calm line, a filter
    /// that runs but covers no layer shakes the trace, and a filter that lands on
    /// layers shakes it hard.
    static func reachLevel(forwards: Int, layers: Int, perForward: Double) -> Double {
        guard forwards > 0 else { return 0 }
        guard layers > 0 else { return 0.35 }
        return min(1.0, 0.82 + 0.18 * min(1, perForward / 8))
    }

    /// Layers the filter actually touched per forward. Zero means the profile
    /// covers no layer of this model, so the projection runs but changes nothing.
    var layersPerForward: Double {
        guard steeredForwards > 0 else { return 0 }
        return Double(layersProjected) / Double(steeredForwards)
    }

    var reachSummary: String {
        guard steeredForwards > 0 else {
            return String(localized: "steering.metrics.reach_idle",
                          defaultValue: "No forward yet",
                          comment: "Reach value before the first steered forward")
        }
        guard layersProjected > 0 else {
            return String(localized: "steering.metrics.reach_none",
                          defaultValue: "0 points — filter runs but covers nothing here",
                          comment: "Reach value when the profile matches no layer of the model")
        }
        return String(format: "%.0f", layersPerForward)
    }

    /// Tokens the server attributed to the alias currently being served. The
    /// adapter records them under `generated_tokens@<alias>`.
    var aliasGeneratedTokens: Int {
        guard let alias = status?.readyAliases.first else { return 0 }
        return status?.stats?["generated_tokens@\(alias)"] ?? 0
    }

    var aliasPromptTokens: Int {
        guard let alias = status?.readyAliases.first else { return 0 }
        return status?.stats?["prompt_tokens@\(alias)"] ?? 0
    }

    var aliasSummary: String {
        guard let status else { return "—" }
        let ready = status.readyAliases
        return ready.isEmpty
            ? String(localized: "steering.metrics.none",
                     defaultValue: "None",
                     comment: "Value shown when no steering alias is ready")
            : ready.joined(separator: ", ")
    }

    var load: SteeringLoad {
        // Only the inputs travel with the view; intensity is derived per frame in
        // `draw` from the draw clock, so it stays continuous instead of stepping
        // once per poll.
        let streaming = min(1, max(0, tokensPerSecond / 40))
        var load = SteeringLoad()
        load.period = 1.2
        load.tokenLoad = streaming
        load.errorPulse = errorPulse
        load.errorAt = errorAt
        load.targetIntensity = currentIntensity
        load.lastForwardAt = lastForwardAt
        load.intensityFrom = intensityFrom
        load.intensityChangedAt = intensityChangedAt
        return load
    }

    func startClock() {
        clockTimer?.invalidate()
        clock = Date().timeIntervalSinceReferenceDate
        clockTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            self?.clock = Date().timeIntervalSinceReferenceDate
        }
    }

    func stopClock() {
        clockTimer?.invalidate()
        clockTimer = nil
    }

    func run(services: AppServices) async {
        await loadEnabled(services: services)
        var nextModels = Date.distantPast
        while !Task.isCancelled {
            if !paused {
                await refresh(services: services)
            }
            // The model list barely changes; the status sample is the hot one.
            if !paused, Date() >= nextModels {
                await loadModels(config: services.config)
                nextModels = Date().addingTimeInterval(10)
            }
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
            tokensPerSecond = 0
            lastErrorCount = 0
            phase = .inactive(String(localized: "steering.phase.disabled",
                                     defaultValue: "The server has not loaded steering. Turn it on above, then restart the server.",
                                     comment: "Detector detail when the steering middleware is not installed"))
        } catch {
            status = nil
            requestsPerMinute = 0
            lastSample = nil
            tokensPerSecond = 0
            lastErrorCount = 0
            phase = .unreachable(error.omlxDescription)
        }
    }

    /// Where the profile files live. The status payload carries the folder the
    /// running server actually reads; `resolveProfilesDir()` only guesses before
    /// a server has answered.
    private(set) var profilesDir: URL = SteeringScreenVM.resolveProfilesDir()

    /// Rename a profile's alias. The file name and the `alias` field must agree,
    /// so both change together; the server picks it up on the next start.
    func renameAlias(_ old: String, to new: String) throws {
        try Self.renameProfile(in: profilesDir, from: old, to: new)
        aliasCache = nil
        restartRequired = true
        lastError = nil
    }

    /// Move a profile to a new alias: write a sibling temp file, move it into
    /// place, then drop the old one. A failed step removes what it wrote, so a
    /// half-done rename never leaves two profiles or a truncated one.
    static func renameProfile(in dir: URL, from old: String, to new: String) throws {
        guard new != old else { return }
        guard isValidAlias(new) else { throw AliasError.invalid }
        let source = dir.appending(path: "\(old).json")
        let target = dir.appending(path: "\(new).json")
        guard FileManager.default.fileExists(atPath: source.path) else { throw AliasError.notFound }
        guard !FileManager.default.fileExists(atPath: target.path) else { throw AliasError.exists }
        guard let parsed = try? JSONSerialization.jsonObject(with: Data(contentsOf: source)) else {
            throw AliasError.corrupt
        }
        guard var object = parsed as? [String: Any] else { throw AliasError.corrupt }
        object["alias"] = new
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        let temporary = dir.appending(path: ".alias-rename.tmp")
        do {
            try data.write(to: temporary, options: .atomic)
            try FileManager.default.moveItem(at: temporary, to: target)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
        do {
            try FileManager.default.removeItem(at: source)
        } catch {
            try? FileManager.default.removeItem(at: target)
            throw error
        }
    }

    /// A profile file name is also the model id clients send, so it accepts
    /// nothing the middleware could not route.
    private static func isValidAlias(_ name: String) -> Bool {
        !name.isEmpty
            && !name.hasPrefix(".")
            && name == name.trimmingCharacters(in: .whitespacesAndNewlines)
            && !name.contains("/")
            && !name.contains(":")
    }

    enum AliasError: LocalizedError, Equatable {
        case invalid
        case exists
        case notFound
        case corrupt

        var errorDescription: String? {
            switch self {
            case .invalid: return String(localized: "steering.alias.invalid",
                                        defaultValue: "Alias cannot be empty, start with '.', contain / or :, or have leading or trailing spaces.",
                                        comment: "Alias rename validation")
            case .exists: return String(localized: "steering.alias.exists",
                                       defaultValue: "A profile with that name already exists.",
                                       comment: "Alias rename conflict")
            case .notFound: return String(localized: "steering.alias.not_found",
                                         defaultValue: "The profile file no longer exists.",
                                         comment: "Alias rename source missing")
            case .corrupt: return String(localized: "steering.alias.corrupt",
                                        defaultValue: "The profile is not a JSON object.",
                                        comment: "Alias rename source is not a JSON object")
            }
        }
    }

    func setBaseModel(_ next: String?, client: OMLXClient) async {
        do {
            // The server reads an empty string as "no override".
            _ = try await client.updateGlobalSettings(
                GlobalSettingsPatch(
                    steering: GlobalSettingsDTO.SteeringSettings(baseModel: next ?? "")
                )
            )
            savedBaseModel = next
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

    /// The folder that actually holds profiles, whether or not a server answers.
    /// Fallback only: a reachable server reports its own folder on the status
    /// route, and that one wins.
    static func resolveProfilesDir() -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        for name in ["omlx-ecg-data", "omlx-steer-data"] {
            let candidate = home.appending(path: "\(name)/profiles")
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        return home.appending(path: "omlx-ecg-data/profiles")
    }

    /// Base model ids the server currently offers, for the alias target picker.
    private func loadModels(config: AppConfig) async {
        guard let url = AppConfig.httpURL(
            host: config.host, port: config.port, path: "/v1/models"
        ) else { return }
        var request = URLRequest(url: url, timeoutInterval: 5)
        if let key = Self.liveKey(fallback: config.apiKey), !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = object["data"] as? [[String: Any]]
        else { return }
        let next = list.compactMap { $0["id"] as? String }.sorted()
        // The list barely changes; assigning it every poll redraws the picker.
        if next != modelOptions { modelOptions = next }
    }

    private func loadEnabled(services: AppServices) async {
        do {
            let settings = try await services.client.getGlobalSettings()
            enabled = settings.steering?.enabled ?? false
            savedBaseModel = settings.steering?.baseModel
            if let dir = settings.steering?.profilesDir, !dir.isEmpty {
                profilesDir = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath)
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
        let servedTokens = next.readyAliases.first
            .flatMap { next.stats?["generated_tokens@\($0)"] } ?? 0
        if let last = lastSample {
            let seconds = now.timeIntervalSince(last.time)
            if seconds >= 0.5 {
                let requests = max(0, next.requests - last.requests)
                requestsPerMinute = Double(requests) / seconds * 60
                tokensPerSecond = Double(max(0, servedTokens - last.tokens)) / seconds
            }
        }
        let forwards = next.stats?["steered_forwards"] ?? 0
        if forwards > lastForwardCount { lastForwardAt = now.timeIntervalSinceReferenceDate }
        lastForwardCount = forwards
        lastSample = (now, next.requests, servedTokens)

        // Ease the intensity: a jump between polls must not look like a glitch.
        // Eight layers reads as a full filter: a small model cannot reach 32,
        // and scaling by a large model's depth would leave every trace flat.
        let reach = Self.reachLevel(
            forwards: steeredForwards,
            layers: layersProjected,
            perForward: layersPerForward
        )
        if abs(reach - currentIntensity) > 0.04 {
            intensityFrom = currentIntensity
            intensityChangedAt = now.timeIntervalSinceReferenceDate
        }
        currentIntensity = reach

        let errors = next.stats?["errors"] ?? 0
        if errors > lastErrorCount { pulseError() }
        lastErrorCount = errors

        status = next
        phase = Self.phase(for: next)
        if let dir = next.profilesDir, !dir.isEmpty {
            profilesDir = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath)
        }
        // Re-list the folder with the poll rather than on every render.
        aliasCache = nil
    }

    /// Records when the error arrived; the trace fades it out on its own, so a
    /// flash does not depend on a timer firing at the right moment.
    private func pulseError() {
        errorPulse = true
        errorAt = Date().timeIntervalSinceReferenceDate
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


    /// The key the server is running with right now. Reading it from the startup
    /// snapshot misses a key that was written after launch, and every /v1 call
    /// then answers 401.
    private static func liveKey(fallback: String?) -> String? {
        if let key = AppConfig.load().apiKey, !key.isEmpty { return key }
        return fallback
    }

    private static func fetchStatus(config: AppConfig) async throws -> SteeringStatusDTO {
        guard let url = AppConfig.httpURL(
            host: config.host, port: config.port, path: "/v1/omlx-ecg/status"
        ) else {
            throw OMLXClientError.invalidURL
        }
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let key = Self.liveKey(fallback: config.apiKey), !key.isEmpty {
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
