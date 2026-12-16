import SwiftUI
import wBlockCoreService

extension SafariHealthMonitor {
    func status(
        filterManager: AppFilterManager,
        lastUpdatedDate: Date?
    ) -> SafariHealthStatus {
        let hasHitRuleLimit = filterManager.lastRuleCount > 0
            && filterManager.lastRuleCount >= filterManager.safariRuleCapacity
        let isApplying = filterManager.isApplyInFlight || filterManager.hasQueuedBasicAutoApply
        let isCheckingForUpdates = !isApplying
            && (filterManager.isLoading || filterManager.isAutoUpdateRunning)
        let hasFailed = filterManager.hasError || !filterManager.failedReloadTargets.isEmpty
        return status(
            pausedComponents: filterManager.pausedComponents,
            hasHitRuleLimit: hasHitRuleLimit,
            isApplying: isApplying,
            isCheckingForUpdates: isCheckingForUpdates,
            hasFailed: hasFailed,
            lastUpdatedDate: lastUpdatedDate
        )
    }
}

/// Safari extension status medallion shared by the Filters Hero and Onboarding
/// Safari Setup.
///
/// Shows a calm soft-tinted shield medallion with a 1pt hairline edge when
/// healthy, paused, or failed. Draws a flush 2.5pt progress stroke along the
/// same perimeter while applying (zero extra height or layout shift), and a
/// segmented `N`-arc ring only when Safari extensions are turned off.
struct ExtensionStatusRing: View {
    let arcStates: [Bool]
    let isWelded: Bool
    let status: SafariHealthStatus
    let weldCelebrationCount: Int
    var applyProgress: Double? = nil
    var medallionSize: CGFloat = 56

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var gapDegrees: Double = 10

    private var showsProgressRing: Bool {
        status == .applying || status == .checkingForUpdates
    }

    private var showsSegmentedRing: Bool {
        !showsProgressRing && (status.isExtensionDegraded || (!isWelded && gapDegrees > 0.05))
    }

    private var ringLineWidth: CGFloat { medallionSize >= 56 ? 2.5 : 2 }
    private var innerDiscSize: CGFloat { showsSegmentedRing ? medallionSize - 10 : medallionSize }
    private var symbolSize: CGFloat { medallionSize * (24.0 / 56.0) }
    private var emerald: Color { Color(red: 0.16, green: 0.78, blue: 0.42) }

    var body: some View {
        ZStack {
            // Soft tinted medallion disc with subtle hairline edge
            Circle()
                .fill(status.tone.color.opacity(0.12))
                .overlay(
                    Circle()
                        .strokeBorder(
                            status.tone.color.opacity((showsSegmentedRing || showsProgressRing) ? 0 : 0.22),
                            lineWidth: 1
                        )
                )
                .frame(width: innerDiscSize, height: innerDiscSize)

            // Flush perimeter progress ring while applying or checking (zero moat, zero height shift)
            if showsProgressRing {
                applyingRingLayer
                    .padding(ringLineWidth / 2)
                    .frame(width: medallionSize, height: medallionSize)
            } else if showsSegmentedRing {
                // Segmented arc ring only while Safari extensions need attention
                SegmentedExtensionRingShapeLayer(
                    arcStates: arcStates.isEmpty ? Array(repeating: false, count: 5) : arcStates,
                    gapDegrees: gapDegrees,
                    lineWidth: ringLineWidth,
                    litColor: emerald,
                    dimColor: Color.primary.opacity(0.14)
                )
                .padding(ringLineWidth / 2)
                .frame(width: medallionSize, height: medallionSize)
                .transition(.opacity)
            }

            // Center shield glyph
            shieldSymbol
        }
        .frame(width: medallionSize, height: medallionSize)
        .motion(.fade, value: showsSegmentedRing)
        .onAppear {
            gapDegrees = isWelded ? 0 : 10
        }
        .onChangeCompat(of: isWelded) { _, welded in
            if welded {
                withMotion(.accent, reduceMotion: reduceMotion) {
                    gapDegrees = 0
                }
            } else {
                withMotion(.fade, reduceMotion: reduceMotion) {
                    gapDegrees = 10
                }
            }
        }
        .onChangeCompat(of: weldCelebrationCount) { _, _ in
            Haptics.play(.success)
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var applyingRingLayer: some View {
        ZStack {
            Circle()
                .stroke(Color.accentColor.opacity(0.16), lineWidth: ringLineWidth)
            if status == .applying, let applyProgress, applyProgress > 0 {
                Circle()
                    .trim(from: 0, to: max(0.05, min(1, CGFloat(applyProgress))))
                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: ringLineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .motion(.fade, value: applyProgress)
            } else if reduceMotion {
                Circle()
                    .stroke(Color.accentColor.opacity(0.65), lineWidth: ringLineWidth)
            } else {
                IndeterminateOrbitArc(lineWidth: ringLineWidth)
            }
        }
    }

    @ViewBuilder
    private var shieldSymbol: some View {
        let icon = Image(systemName: status.symbolName)
            .font(.system(size: symbolSize, weight: .semibold))
            .foregroundStyle(status.tone.color)

        if #available(iOS 17.0, macOS 14.0, *) {
            icon
                .symbolEffect(.bounce, value: weldCelebrationCount)
        } else {
            icon
        }
    }
}

private struct IndeterminateOrbitArc: View {
    let lineWidth: CGFloat
    @State private var spinning = false

    var body: some View {
        Circle()
            .trim(from: 0, to: 0.28)
            .stroke(Color.accentColor, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
            .rotationEffect(.degrees(spinning ? 270 : -90))
            .onAppear {
                withAnimation(Motion.spin) {
                    spinning = true
                }
            }
    }
}

/// Animatable segmented arc ring so `gapDegrees` interpolates smoothly to 0° during weld.
private struct SegmentedExtensionRingShapeLayer: View, Animatable {
    let arcStates: [Bool]
    var gapDegrees: Double
    let lineWidth: CGFloat
    let litColor: Color
    let dimColor: Color

    var animatableData: Double {
        get { gapDegrees }
        set { gapDegrees = newValue }
    }

    var body: some View {
        let count = max(1, arcStates.count)
        let pitch = 360.0 / Double(count)
        ZStack {
            ForEach(0..<count, id: \.self) { index in
                let startDeg = -90.0 + Double(index) * pitch + gapDegrees / 2.0
                let endDeg = -90.0 + Double(index + 1) * pitch - gapDegrees / 2.0
                ExtensionArcShape(startDegrees: startDeg, endDegrees: endDeg)
                    .stroke(
                        arcStates[index] ? litColor : dimColor,
                        style: StrokeStyle(lineWidth: lineWidth, lineCap: .butt)
                    )
            }
        }
    }
}

private struct ExtensionArcShape: Shape {
    var startDegrees: Double
    var endDegrees: Double

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) / 2
        path.addArc(
            center: center,
            radius: radius,
            startAngle: .degrees(startDegrees),
            endAngle: .degrees(endDegrees),
            clockwise: false
        )
        return path
    }
}

/// Subtle `<10%` top radial atmospheric wash drawn on the scroll container behind
/// the hero. Fades cleanly with scroll offset and is hidden under Reduce Transparency.
/// Unboxed Hero (~126pt healthy) sitting at the top of Basic Filters.
struct ProtectionHero: View {
    let status: SafariHealthStatus
    let arcStates: [Bool]
    let isWelded: Bool
    let weldCelebrationCount: Int
    var applyProgress: Double? = nil
    var statusSubtitleOverride: String? = nil
    let onTapHero: () -> Void
    let onAction: (SafariHealthStatus.Action) -> Void

    var body: some View {
        VStack(spacing: 10) {
            Button(action: onTapHero) {
                heroLabel
            }
            #if os(iOS)
            .buttonStyle(.borderless)
            #else
            .buttonStyle(.plain)
            #endif
            .noFocusRingCompat()
            .accessibilityElement(children: .combine)
            .accessibilityHint(Text("Shows Safari extension status"))

            if let action = status.action, let ctaTitle = status.ctaTitle {
                Button(ctaTitle) {
                    onAction(action)
                }
                .buttonStyle(.borderedProminent)
                .tint(status.tone == .gray ? Color.accentColor : status.tone.color)
                .controlSize(.small)
                .padding(.top, 2)
            }
        }
        .padding(.top, 8)
        .padding(.bottom, 10)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity)
        #if os(iOS)
        // Absorb blank-space taps inside the iOS List cell so UIKit/SwiftUI does
        // not forward them to the nearest Button in the row.
        .background {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture {}
        }
        #endif
    }

    private var heroLabel: some View {
        VStack(spacing: 8) {
            ExtensionStatusRing(
                arcStates: arcStates,
                isWelded: isWelded,
                status: status,
                weldCelebrationCount: weldCelebrationCount,
                applyProgress: applyProgress,
                medallionSize: 56
            )

            VStack(spacing: 2) {
                HStack(spacing: 4) {
                    Text(status.title)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.primary)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                subtitleView
            }
        }
        .padding(.horizontal, 12)
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    @ViewBuilder
    private var subtitleView: some View {
        if case .protected(.some) = status, statusSubtitleOverride == nil {
            TimelineView(.periodic(from: .now, by: 30)) { context in
                subtitleText(status.subtitle(now: context.date))
            }
        } else {
            subtitleText((status.isProtected ? statusSubtitleOverride : nil) ?? status.subtitle())
        }
    }

    private func subtitleText(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Compact unhealthy banner surfaced in Advanced mode when Safari extensions are off.
struct SafariHealthCompactBanner: View {
    let status: SafariHealthStatus
    let onTapDetail: () -> Void
    let onOpenSettings: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onTapDetail) {
                HStack(spacing: 10) {
                    Image(systemName: status.symbolName)
                        .font(.title3)
                        .foregroundStyle(status.tone.color)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(status.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text(status.subtitle())
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .layoutPriority(1)
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .noFocusRingCompat()

            Button(String(localized: "Open Settings")) {
                onOpenSettings()
            }
            .buttonStyle(.borderedProminent)
            .tint(status.tone.color)
            .controlSize(.small)
            .fixedSize()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Compact bottom status accessory for iOS when status != Protected and the Hero
/// has scrolled off screen or the user is on Extras / Settings.
struct SafariHealthBottomAccessory: View {
    let status: SafariHealthStatus
    let onTap: () -> Void
    let onAction: (SafariHealthStatus.Action) -> Void
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onTap) {
                HStack(spacing: 8) {
                    Image(systemName: status.symbolName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(status.tone.color)
                    Text(status.title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .layoutPriority(1)

            if let action = status.action, let ctaTitle = status.ctaTitle {
                compactActionButton(action: action, fullTitle: ctaTitle)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private func compactActionButton(action: SafariHealthStatus.Action, fullTitle: String) -> some View {
        let compactTitle: String = {
            switch action {
            case .openSafariSettings: return String(localized: "Open Settings")
            case .resume: return String(localized: "Resume")
            case .tryAgain: return String(localized: "Retry")
            case .reviewRuleLimit: return String(localized: "Review")
            }
        }()

        #if os(iOS)
        let title = horizontalSizeClass == .compact ? compactTitle : fullTitle
        #else
        let title = fullTitle
        #endif
        accessoryButton(title: title, action: action)
    }

    private func accessoryButton(title: String, action: SafariHealthStatus.Action) -> some View {
        Button(title) {
            onAction(action)
        }
        .font(.caption.weight(.semibold))
        .buttonStyle(.borderedProminent)
        .tint(status.tone == .gray ? Color.accentColor : status.tone.color)
        .controlSize(.mini)
        .fixedSize()
    }
}
