import SwiftUI
#if os(iOS)
import UIKit
#endif

extension View {
    @ViewBuilder
    func unifiedTabListStyle() -> some View {
        #if os(iOS)
        listStyle(.insetGrouped)
            .readableIPadContentWidth()
            .modifier(TabListBottomMargin())
        #else
        // .inset renders rounded card sections like System Settings on macOS.
        listStyle(.inset)
        #endif
    }

    func unifiedTabCardSectionRow() -> some View {
        listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
            .hiddenListRowSeparatorCompat()
            .listRowBackground(Color.clear)
            #if os(iOS)
            .background(ListRowCornerUnclipper())
            #endif
    }
}

#if os(iOS)
/// The last card ends the same 16 points above the tab bar as the side
/// margins and the Mac lists, instead of the list's taller default (#999).
private struct TabListBottomMargin: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 17.0, *) {
            content.contentMargins(.bottom, 16, for: .scrollContent)
        } else {
            content
        }
    }
}

/// Prevents UIKit's `.insetGrouped` list cell from clipping custom multi-card
/// rows (Core Trio tiles, top `StatCard` pairs) to the outer section corner
/// radius (26pt on iOS 26+), which otherwise shaves only the outer corners of
/// edge cards.
private struct ListRowCornerUnclipper: UIViewRepresentable {
    func makeUIView(context: Context) -> ProbeView {
        ProbeView()
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        uiView.unclipCell()
    }

    static func dismantleUIView(_ uiView: ProbeView, coordinator: ()) {
        uiView.tearDown()
    }

    final class ProbeView: UIView {
        private weak var observedCell: UIView?
        private var masksToBoundsObservation: NSKeyValueObservation?
        private var isUnclipping = false

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            backgroundColor = .clear
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            if superview == nil {
                tearDown()
            } else {
                unclipCell()
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil {
                unclipCell()
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            unclipCell()
        }

        func tearDown() {
            masksToBoundsObservation?.invalidate()
            masksToBoundsObservation = nil
            observedCell = nil
        }

        func unclipCell() {
            guard let cell = enclosingCell() else { return }
            if observedCell !== cell {
                masksToBoundsObservation?.invalidate()
                observedCell = cell
                masksToBoundsObservation = cell.layer.observe(\.masksToBounds, options: [.new]) { [weak self, weak cell] _, change in
                    guard change.newValue == true else { return }
                    MainActor.assumeIsolated {
                        guard let self, let cell, !self.isUnclipping else { return }
                        self.clearClipping(on: cell)
                    }
                }
            }
            clearClipping(on: cell)
        }

        private func clearClipping(on cell: UIView) {
            isUnclipping = true
            defer { isUnclipping = false }

            if cell.clipsToBounds {
                cell.clipsToBounds = false
            }
            if cell.layer.masksToBounds {
                cell.layer.masksToBounds = false
            }
            if cell.layer.cornerRadius != 0 {
                cell.layer.cornerRadius = 0
            }
            if #available(iOS 26.0, *) {
                let unrounded = UICornerConfiguration.corners(radius: .fixed(0))
                if cell.cornerConfiguration != unrounded {
                    cell.cornerConfiguration = unrounded
                }
            }
        }

        private func enclosingCell() -> UIView? {
            var current: UIView? = superview
            while let view = current {
                if view is UICollectionViewCell || view is UITableViewCell {
                    return view
                }
                current = view.superview
            }
            return nil
        }
    }
}
#endif
