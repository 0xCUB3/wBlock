import SwiftUI
#if os(iOS)
import ObjectiveC.runtime
import UIKit
#endif

@MainActor
final class AppTabSelection: ObservableObject {
    @Published var value = 0
}

/// Owns selection invalidation while keeping the supplied page values unchanged.
struct AppTabView<Filters: View, Userscripts: View, Settings: View, Accessory: View>: View {
    @ObservedObject var selection: AppTabSelection
    let filters: Filters
    let userscripts: Userscripts
    let settings: Settings
    var secondTabTitle: LocalizedStringKey = "Userscripts"
    var tabBarIdentity: String = "advanced"
    /// Takes the selected tab because only this view observes it. A caller that
    /// decided up front kept showing or hiding the banner for the previous tab.
    var showsBottomAccessory: (Int) -> Bool = { _ in false }
    let bottomAccessory: () -> Accessory
    #if os(iOS)
    @State private var tabReselectToken = 0
    #endif

    init(
        selection: AppTabSelection,
        filters: Filters,
        userscripts: Userscripts,
        settings: Settings,
        secondTabTitle: LocalizedStringKey = "Userscripts",
        tabBarIdentity: String = "advanced",
        showsBottomAccessory: @escaping (Int) -> Bool = { _ in false },
        @ViewBuilder bottomAccessory: @escaping () -> Accessory
    ) {
        self.selection = selection
        self.filters = filters
        self.userscripts = userscripts
        self.settings = settings
        self.secondTabTitle = secondTabTitle
        self.tabBarIdentity = tabBarIdentity
        self.showsBottomAccessory = showsBottomAccessory
        self.bottomAccessory = bottomAccessory
    }

    private var isBottomAccessoryEnabled: Bool { showsBottomAccessory(selection.value) }

    var body: some View {
        #if os(macOS)
        Group {
            if #available(macOS 26.0, *) {
                nativeTabs
            } else {
                legacyTabs
            }
        }
        .background(MacTabReselectMonitor())
        .modifier(
            MacBottomAccessoryCompat(
                isEnabled: isBottomAccessoryEnabled,
                accessory: bottomAccessory
            )
        )
        #else
        iosTabs.modifier(
            TabBottomAccessoryCompat(
                isEnabled: isBottomAccessoryEnabled,
                accessory: bottomAccessory
            )
        )
        #endif
    }

    #if os(macOS)
    private var nativeTabs: some View {
        // Recreate the macOS 26 tab bar when the second tab's title changes
        // ("Extras" <-> "Userscripts") so AppKit does not leave a stale
        // selection pill rendered on the resized segment.
        TabView(selection: $selection.value) {
            filters
                .tag(0)
                .tabItem { Label("Filters", systemImage: "shield.lefthalf.filled") }
            userscripts
                .tag(1)
                .tabItem { Label(secondTabTitle, systemImage: "puzzlepiece.extension") }
            settings
                .tag(2)
                .tabItem { Label("Settings", systemImage: "gear") }
        }
        .id(tabBarIdentity)
        .frame(minWidth: MacTabWindow.minimumWidth, idealWidth: max(540, MacTabWindow.minimumWidth), minHeight: 550, idealHeight: 720)
    }
    #else
    /// Hosts each tab's `NavigationStack` directly inside iOS 18+ `Tab` with no
    /// conditional wrapper around the stack so iPadOS's floating tab bar merges
    /// cleanly with each tab's navigation bar instead of pushing the toolbar and
    /// content down (#1162, #1168). On iOS 15-17 there is no floating tab bar;
    /// each tab owns its own `CompatibleNavigationStack` so Settings' modal and
    /// file presentation modifiers stay outside `NavigationStack` and avoid the
    /// iOS 17 push layout feedback loop.
    @ViewBuilder
    private var iosTabs: some View {
        if #available(iOS 18.0, *) {
            TabView(selection: iosSelectionBinding) {
                Tab("Filters", systemImage: "shield.lefthalf.filled", value: 0) {
                    NavigationStack {
                        filters
                            .background(tabBarControllerBridge(tabIndex: 0))
                            .modifier(legacyTabBottomAccessory)
                    }
                }
                Tab(secondTabTitle, systemImage: "puzzlepiece.extension", value: 1) {
                    NavigationStack {
                        userscripts
                            .background(tabBarControllerBridge(tabIndex: 1))
                            .modifier(legacyTabBottomAccessory)
                    }
                }
                Tab("Settings", systemImage: "gear", value: 2) {
                    NavigationStack {
                        settings
                            .background(tabBarControllerBridge(tabIndex: 2))
                            .modifier(legacyTabBottomAccessory)
                    }
                }
            }
        } else {
            TabView(selection: iosSelectionBinding) {
                filters
                    .background(tabBarControllerBridge(tabIndex: 0))
                    .modifier(legacyTabBottomAccessory)
                    .tag(0)
                    .tabItem { Label("Filters", systemImage: "shield.lefthalf.filled") }
                userscripts
                    .background(tabBarControllerBridge(tabIndex: 1))
                    .modifier(legacyTabBottomAccessory)
                    .tag(1)
                    .tabItem { Label(secondTabTitle, systemImage: "puzzlepiece.extension") }
                settings
                    .background(tabBarControllerBridge(tabIndex: 2))
                    .modifier(legacyTabBottomAccessory)
                    .tag(2)
                    .tabItem { Label("Settings", systemImage: "gear") }
            }
        }
    }

    private var iosSelectionBinding: Binding<Int> {
        Binding(
            get: { selection.value },
            set: { newValue in
                if newValue == selection.value {
                    tabReselectToken &+= 1
                } else {
                    selection.value = newValue
                }
            }
        )
    }

    private var legacyTabBottomAccessory: LegacyTabBottomAccessory<Accessory> {
        LegacyTabBottomAccessory(
            isEnabled: isBottomAccessoryEnabled,
            accessory: bottomAccessory
        )
    }

    private func tabBarControllerBridge(tabIndex: Int) -> some View {
        TabBarControllerBridge(
            tabIndex: tabIndex,
            selectedTab: selection.value,
            reselectToken: tabReselectToken
        )
        .frame(width: 0, height: 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
    #endif

    #if os(macOS)
    private var legacyTabs: some View {
        Group {
            switch selection.value {
            case 1:
                userscripts
            case 2:
                settings
            default:
                filters
            }
        }
        .frame(minWidth: 480, idealWidth: 540, minHeight: 550, idealHeight: 720)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("wBlock", selection: $selection.value) {
                    Text("Filters").tag(0)
                    Text(secondTabTitle).tag(1)
                    Text("Settings").tag(2)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 300)
            }
        }
    }
    #endif
}

extension AppTabView where Accessory == EmptyView {
    init(
        selection: AppTabSelection,
        filters: Filters,
        userscripts: Userscripts,
        settings: Settings,
        secondTabTitle: LocalizedStringKey = "Userscripts"
    ) {
        self.init(
            selection: selection,
            filters: filters,
            userscripts: userscripts,
            settings: settings,
            secondTabTitle: secondTabTitle,
            bottomAccessory: { EmptyView() }
        )
    }
}

#if os(iOS)
/// Bridges `UITabBarController` for two behaviors SwiftUI does not handle:
/// 1. On iPadOS 18+, reconciles floating tab bar safe-area integration on initial
///    launch (#1168).
/// 2. On iOS/iPadOS, scrolls the active tab's root scroll view to the top when
///    the user taps the already-selected tab bar item.
private struct TabBarControllerBridge: UIViewControllerRepresentable {
    let tabIndex: Int
    let selectedTab: Int
    let reselectToken: Int

    func makeUIViewController(context: Context) -> BridgeViewController {
        BridgeViewController()
    }

    func updateUIViewController(_ uiViewController: BridgeViewController, context: Context) {
        uiViewController.attachIfNeeded()
        uiViewController.reconcileIfNeeded()
        if tabIndex == selectedTab, reselectToken != uiViewController.lastReselectToken {
            uiViewController.lastReselectToken = reselectToken
            if reselectToken > 0 {
                uiViewController.handleSwiftUIRetap()
            }
        } else {
            uiViewController.lastReselectToken = reselectToken
        }
    }

    final class BridgeViewController: UIViewController {
        private var didReconcile = false
        var lastReselectToken = 0

        override func loadView() {
            let emptyView = UIView(frame: .zero)
            emptyView.isUserInteractionEnabled = false
            emptyView.isHidden = true
            view = emptyView
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            attachIfNeeded()
            reconcileIfNeeded()
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            attachIfNeeded()
            reconcileIfNeeded()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            attachIfNeeded()
            reconcileIfNeeded()
            didReconcile = true
        }

        func attachIfNeeded() {
            guard let tabBarController else { return }
            TabBarReselectCoordinator.installIfNeeded(on: tabBarController)
        }

        func handleSwiftUIRetap() {
            guard let tabBarController else { return }
            TabBarReselectCoordinator.installIfNeeded(on: tabBarController)
                .handleSwiftUIRetap()
        }

        func reconcileIfNeeded() {
            guard #available(iOS 18.0, *),
                  !didReconcile,
                  let tabBarController = tabBarController,
                  let selected = tabBarController.selectedViewController,
                  !tabBarController.isTabBarHidden,
                  selected.children.contains(where: { $0 is UINavigationController }),
                  selected.view.safeAreaInsets.top > tabBarController.view.safeAreaInsets.top + 1
            else { return }

            didReconcile = true
            UIView.performWithoutAnimation {
                tabBarController.setTabBarHidden(true, animated: false)
                tabBarController.view.layoutIfNeeded()
                tabBarController.setTabBarHidden(false, animated: false)
                tabBarController.view.layoutIfNeeded()
            }
        }
    }
}

@MainActor
private final class TabBarReselectCoordinator: NSObject, UIGestureRecognizerDelegate {
    private static var associatedKey: UInt8 = 0

    private weak var tabBarController: UITabBarController?
    private var selectedIndexOnTouch = NSNotFound
    private var navDepthOnTouch = 0
    private var hadPresentedModalOnTouch = false
    private var lastScrollTriggerTime: CFTimeInterval = 0

    @discardableResult
    static func installIfNeeded(on tabBarController: UITabBarController) -> TabBarReselectCoordinator {
        if let existing = objc_getAssociatedObject(tabBarController, &associatedKey) as? TabBarReselectCoordinator {
            return existing
        }
        let coordinator = TabBarReselectCoordinator(tabBarController: tabBarController)
        objc_setAssociatedObject(tabBarController, &associatedKey, coordinator, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return coordinator
    }

    private init(tabBarController: UITabBarController) {
        self.tabBarController = tabBarController
        super.init()
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTabBarTap(_:)))
        tap.cancelsTouchesInView = false
        tap.delaysTouchesBegan = false
        tap.delaysTouchesEnded = false
        tap.delegate = self
        tabBarController.tabBar.addGestureRecognizer(tap)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let tabBarController, !tabBarController.tabBar.isHidden else { return false }
        let tabBar = tabBarController.tabBar
        guard tabBar.bounds.contains(touch.location(in: tabBar)),
              !Self.isInsideTextInput(touch.view)
        else { return false }
        selectedIndexOnTouch = tabBarController.selectedIndex
        navDepthOnTouch = Self.navigationController(in: tabBarController.selectedViewController)?.viewControllers.count ?? 0
        hadPresentedModalOnTouch = tabBarController.selectedViewController?.presentedViewController != nil
        return true
    }

    @objc private func handleTabBarTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended, let tabBarController else { return }
        let touchedIndex = selectedIndexOnTouch
        let touchedDepth = navDepthOnTouch
        let touchedModal = hadPresentedModalOnTouch
        DispatchQueue.main.async { [weak self, weak tabBarController] in
            guard let self, let tabBarController,
                  tabBarController.selectedIndex == touchedIndex,
                  !touchedModal,
                  tabBarController.selectedViewController?.presentedViewController == nil,
                  touchedDepth <= 1
            else { return }
            let currentNav = Self.navigationController(in: tabBarController.selectedViewController)
            guard (currentNav?.viewControllers.count ?? 0) <= 1,
                  currentNav?.transitionCoordinator == nil
            else { return }
            self.triggerScrollToTop(in: tabBarController)
        }
    }

    func handleSwiftUIRetap() {
        guard let tabBarController,
              tabBarController.selectedViewController?.presentedViewController == nil
        else { return }
        let currentNav = Self.navigationController(in: tabBarController.selectedViewController)
        guard (currentNav?.viewControllers.count ?? 0) <= 1,
              currentNav?.transitionCoordinator == nil
        else { return }
        triggerScrollToTop(in: tabBarController)
    }

    private func triggerScrollToTop(in tabBarController: UITabBarController) {
        let now = CACurrentMediaTime()
        guard now - lastScrollTriggerTime > 0.2 else { return }
        lastScrollTriggerTime = now

        guard let selected = tabBarController.selectedViewController else { return }
        let nav = Self.navigationController(in: selected)
        let rootVC = nav?.topViewController ?? selected
        guard let rootView = rootVC.view,
              let scrollView = Self.primaryScrollView(in: rootView)
        else { return }

        // Offset past collapsed nav bar height when prefersLargeTitles is active
        // so the large title expands back smoothly instead of stopping inline.
        let topInset = scrollView.adjustedContentInset.top
        let largeTitleExtra: CGFloat
        if let navBar = nav?.navigationBar,
           navBar.prefersLargeTitles,
           rootVC.navigationItem.largeTitleDisplayMode != .never,
           navBar.bounds.height < 64 {
            largeTitleExtra = 52
        } else {
            largeTitleExtra = 0
        }
        let targetY = -(topInset + largeTitleExtra)
        if scrollView.contentOffset.y > targetY + 0.5 {
            scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: targetY), animated: true)
        }
    }

    private static func isInsideTextInput(_ view: UIView?) -> Bool {
        var current = view
        while let v = current {
            if v is UITextField || v is UITextView || v is UISearchBar { return true }
            current = v.superview
        }
        return false
    }

    private static func navigationController(in viewController: UIViewController?) -> UINavigationController? {
        guard let viewController else { return nil }
        if let nav = viewController as? UINavigationController { return nav }
        for child in viewController.children {
            if let nav = navigationController(in: child) { return nav }
        }
        return nil
    }

    private static func primaryScrollView(in rootView: UIView) -> UIScrollView? {
        var best: UIScrollView?
        var bestArea: CGFloat = 0
        var queue: [UIView] = [rootView]
        var index = 0
        while index < queue.count {
            let view = queue[index]
            index += 1
            if view.isHidden || view.alpha < 0.01 || view is UITabBar || view is UINavigationBar {
                continue
            }
            if let scrollView = view as? UIScrollView,
               scrollView.isScrollEnabled,
               scrollView.scrollsToTop,
               scrollView.contentOffset.y > -scrollView.adjustedContentInset.top + 0.5 {
                let area = scrollView.bounds.width * scrollView.bounds.height
                if area > bestArea {
                    bestArea = area
                    best = scrollView
                }
            }
            queue.append(contentsOf: view.subviews)
        }
        return best
    }
}

private struct TabBottomAccessoryCompat<Accessory: View>: ViewModifier {
    let isEnabled: Bool
    let accessory: () -> Accessory

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.1, *) {
            content.tabViewBottomAccessory(isEnabled: isEnabled) {
                accessory()
            }
        } else {
            content
        }
    }
}

/// Renders the bottom status accessory inside each tab on pre-26.1 iOS/iPadOS
/// so `.safeAreaInset(edge: .bottom)` sits above the `UITabBar` instead of
/// covering it.
private struct LegacyTabBottomAccessory<Accessory: View>: ViewModifier {
    let isEnabled: Bool
    let accessory: () -> Accessory

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.1, *) {
            content
        } else {
            content.safeAreaInset(edge: .bottom, spacing: 0) {
                if isEnabled {
                    accessory()
                        .background(.bar, in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5))
                        .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 8)
                }
            }
        }
    }
}
#endif

#if os(macOS)
/// Clicking the tab that is already selected scrolls its page to the top, as on iOS.
/// SwiftUI does not report that click, so watch the toolbar's segmented control.
private struct MacTabReselectMonitor: NSViewRepresentable {
    func makeNSView(context: Context) -> MonitorView { MonitorView() }
    func updateNSView(_ nsView: MonitorView, context: Context) {}

    final class MonitorView: NSView {
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = window == nil ? nil : NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                self?.handleMouseDown(event)
                return event
            }
        }

        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }

        private func handleMouseDown(_ event: NSEvent) {
            guard let window, event.window === window, let content = window.contentView,
                  let control = Self.tabControl(at: event.locationInWindow, outside: content) else { return }
            let clicked = Self.segment(at: control.convert(event.locationInWindow, from: nil), in: control)
            guard clicked == control.selectedSegment else { return }
            // Default mode resumes once the control has finished tracking the click.
            RunLoop.main.perform(inModes: [.default]) { [weak content, weak control] in
                MainActor.assumeIsolated {
                    guard let content, control?.selectedSegment == clicked else { return }
                    Self.scrollToTop(in: content)
                }
            }
        }

        /// The tab picker lives in the toolbar, outside the content view.
        private static func tabControl(at point: NSPoint, outside content: NSView) -> NSSegmentedControl? {
            var view = content.superview?.hitTest(point)
            while let current = view, current !== content {
                if let control = current as? NSSegmentedControl {
                    return control.segmentCount == 3 && control.trackingMode == .selectOne ? control : nil
                }
                view = current.superview
            }
            return nil
        }

        /// The picker gives its segments equal widths.
        private static func segment(at point: NSPoint, in control: NSSegmentedControl) -> Int {
            let index = Int(point.x / (control.bounds.width / CGFloat(control.segmentCount)))
            let clamped = min(max(index, 0), control.segmentCount - 1)
            return control.userInterfaceLayoutDirection == .rightToLeft ? control.segmentCount - 1 - clamped : clamped
        }

        private static func scrollToTop(in content: NSView) {
            var queue = [content]
            var page: NSScrollView?
            while let view = queue.popLast() {
                guard !view.isHidden, view.alphaValue > 0.01 else { continue }
                if let scroll = view as? NSScrollView {
                    let area = scroll.frame.width * scroll.frame.height
                    if area > (page.map { $0.frame.width * $0.frame.height } ?? 0) { page = scroll }
                } else {
                    queue.append(contentsOf: view.subviews)
                }
            }
            guard let page else { return }
            let clip = page.contentView
            let top = NSPoint(x: clip.bounds.minX, y: -page.contentInsets.top)
            guard clip.bounds.minY > top.y + 0.5 else { return }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.3
                clip.animator().setBoundsOrigin(top)
                page.reflectScrolledClipView(clip)
            }
        }
    }
}

private struct MacBottomAccessoryCompat<Accessory: View>: ViewModifier {
    let isEnabled: Bool
    let accessory: () -> Accessory

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if isEnabled {
                    floatingAccessory
                        .padding(.horizontal, 20)
                        .padding(.bottom, 14)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .motion(.layout, value: isEnabled)
    }

    @ViewBuilder
    private var floatingAccessory: some View {
        if #available(macOS 26.0, *) {
            accessory()
                .glassEffect(.regular, in: .capsule)
        } else {
            accessory()
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
        }
    }
}

enum MacTabWindow {
    /// Narrow enough for the toolbar and no narrower. Below it AppKit moved
    /// the tab picker into the overflow menu and packed the other buttons
    /// against it (#1000). The picker's segments share the widest title's
    /// width, about 1.2 times its width at the system font size, so longer
    /// localized titles widen the window instead of hiding the tabs.
    /// Measures both "Userscripts" and "Extras" so switching modes never resizes
    /// the window (#404).
    static let minimumWidth: CGFloat = {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let widestTitle = ["Filters", "Userscripts", "Extras", "Settings"]
            .map { (String(localized: String.LocalizationValue($0)) as NSString).size(withAttributes: [.font: font]).width }
            .max() ?? 0
        return max(480, (290 + 3 * 1.2 * widestTitle).rounded(.up))
    }()
}
#endif
