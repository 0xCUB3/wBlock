import SwiftUI
import wBlockCoreService

/// Shown once to installs that used wBlock before 4.0, explaining the move to
/// Standard/Advanced modes and the uBO-semantics engine. New installs never see it.
enum UpgradeNotice {
    /// Whether the notice is still owed: a device that finished onboarding before
    /// 4.0 and has not dismissed it. A new install never sees it, so it is marked
    /// seen here only when the store loaded cleanly without falling back to defaults.
    static func isPending(
        hasCompletedOnboarding: Bool,
        canMarkNewInstall: Bool = true
    ) -> Bool {
        guard !UpgradeStateStore.hasSeenUpgradeNotice() else { return false }
        guard hasCompletedOnboarding else {
            if canMarkNewInstall {
                markSeen()
            }
            return false
        }
        return true
    }

    /// Called on dismissal, so a notice that never got on screen stays pending.
    static func markSeen() {
        UpgradeStateStore.markUpgradeNoticeSeen()
    }
}

struct UpgradeNoticeView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(AppMode.storageKey) private var appMode: AppMode = .basic
    var onRequestModeSwitch: ((AppMode) -> Void)? = nil

    private var sections: [(symbol: String, title: LocalizedStringKey, body: LocalizedStringKey)] {
        let modeSection: (String, LocalizedStringKey, LocalizedStringKey) = appMode == .basic
            ? (
                "rectangle.split.2x1",
                "A simpler wBlock",
                "wBlock now opens with a simpler layout, with a few switches in place of the long list. It uses the same engine, and your enabled protection stays active. Turn on Show All Lists in Settings → General anytime, or choose Show All Lists below."
            )
            : (
                "rectangle.split.2x1",
                "A simpler layout option",
                "wBlock has a new simpler layout with a few switches in place of the long list. Because you have custom lists or userscripts, wBlock kept showing all your lists. Try the simpler layout below or toggle Show All Lists anytime in Settings → General."
            )

        return [
            modeSection,
            ("shield.lefthalf.filled", "A new engine",
             "This upgrade replaces the AdGuard converter with wBlock's own engine built for uBlock Origin rules, so more rules work in Safari. Your enabled AdGuard lists are swapped for matching uBO lists once downloaded."),
            ("checkmark.circle", "What stays the same",
             "Your custom lists, userscripts, Element Zapper rules, and site settings stay with you, aside from a few retired lists removed for compatibility. Most AdGuard lists remain available under Show All Lists if you want them back."),
            ("wrench.and.screwdriver", "If a site breaks",
             "Turn wBlock off for that site using the wBlock button in Safari, then report it on [GitHub](https://github.com/0xCUB3/wBlock/issues)."),
        ]
    }

    private var alternateModeLabel: LocalizedStringKey {
        appMode == .basic ? "Show All Lists" : "Try Simpler Layout"
    }

    private func switchToAlternateMode() {
        let nextMode: AppMode = appMode == .basic ? .advanced : .basic
        UpgradeNotice.markSeen()
        if let onRequestModeSwitch {
            onRequestModeSwitch(nextMode)
            dismiss()
        } else {
            dismiss()
            NotificationCenter.default.post(name: .wBlockSetAppModeRequest, object: nextMode.rawValue)
        }
    }

    var body: some View {
        SheetContainer(fill: .system) {
            SheetHeader(title: "Welcome to wBlock 4.0") {
                UpgradeNotice.markSeen()
                dismiss()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    ForEach(sections.indices, id: \.self) { index in
                        let section = sections[index]
                        HStack(alignment: .top, spacing: 14) {
                            Image(systemName: section.symbol)
                                .font(.title2)
                                .foregroundStyle(.tint)
                                .frame(width: 32)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(section.title).font(.headline)
                                Text(section.body)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
                .padding(SheetDesign.contentHorizontalPadding)
            }
            SheetBottomToolbar {
                #if os(iOS)
                VStack(spacing: 10) {
                    Button {
                        UpgradeNotice.markSeen()
                        dismiss()
                    } label: {
                        Text("Got It").frame(maxWidth: .infinity)
                    }
                    .primaryActionButtonStyle()

                    Button(action: switchToAlternateMode) {
                        Text(alternateModeLabel).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }
                #else
                Button(action: switchToAlternateMode) {
                    Text(alternateModeLabel).frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                Button {
                    UpgradeNotice.markSeen()
                    dismiss()
                } label: {
                    Text("Got It").frame(maxWidth: .infinity)
                }
                .primaryActionButtonStyle()
                .keyboardShortcut(.defaultAction)
                #endif
            }
        }
        #if os(macOS)
        .macSheetSize(width: 480, idealHeight: 560)
        #endif
    }
}
