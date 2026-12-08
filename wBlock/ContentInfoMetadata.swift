import Foundation
import SwiftUI

nonisolated struct ContentInfoMetadata: Sendable {
    var author: String?
    var homepage: URL?

    static func userscript(_ source: String) -> Self {
        for (start, end) in [("// ==UserScript==", "// ==/UserScript=="), ("==UserStyle==", "==/UserStyle==")] {
            guard let first = source.range(of: start),
                  let last = source.range(of: end, range: first.upperBound..<source.endIndex) else { continue }
            var fields: [String: String] = [:]
            for line in source[first.upperBound..<last.lowerBound].split(whereSeparator: \.isNewline) {
                let clean = line.trimmingCharacters(in: CharacterSet(charactersIn: " /\t*"))
                guard clean.hasPrefix("@") else { continue }
                // Metadata blocks pad values for column alignment, so the
                // remainder after the key still starts with a run of spaces.
                let parts = clean.dropFirst().split(maxSplits: 1, whereSeparator: \.isWhitespace)
                if parts.count == 2 {
                    fields[String(parts[0]).lowercased()] = parts[1].trimmingCharacters(in: .whitespaces)
                }
            }
            return Self(
                author: firstValue(in: fields, keys: ["author"]),
                // A web @namespace is usually the project page, as for
                // TwitchAdSolutions, which names no homepage (#1088).
                homepage: webURL(firstValue(in: fields, keys: ["homepageurl", "homepage", "website", "source", "supporturl"]))
                    ?? webURL(firstValue(in: fields, keys: ["namespace"]))
            )
        }
        return Self()
    }

    static func filterHeader(_ source: String) -> Self {
        var fields: [String: String] = [:]
        for line in source.split(whereSeparator: \.isNewline) {
            let clean = line.trimmingCharacters(in: .whitespaces)
            guard clean.hasPrefix("!") || clean.hasPrefix("#") else { continue }
            let parts = clean.dropFirst().split(separator: ":", maxSplits: 1)
            if parts.count == 2 {
                fields[parts[0].trimmingCharacters(in: .whitespaces).lowercased()] = parts[1].trimmingCharacters(in: .whitespaces)
            }
        }
        return Self(
            author: firstValue(in: fields, keys: ["author", "maintainer"]),
            homepage: webURL(firstValue(in: fields, keys: ["homepage", "website", "source", "supporturl"]))
        )
    }

    private static func firstValue(in fields: [String: String], keys: [String]) -> String? {
        for key in keys {
            guard let value = fields[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { continue }
            return value
        }
        return nil
    }

    private static func webURL(_ value: String?) -> URL? {
        guard let value, let url = URL(string: value), let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme), url.host != nil else { return nil }
        return url
    }
}

/// Copies a URL and briefly swaps its label to a checkmark so the tap is
/// visibly acknowledged.
struct CopyURLButton: View {
    let url: URL
    var iconOnly: Bool = false
    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        Button {
            #if os(iOS)
            UIPasteboard.general.string = url.absoluteString
            #elseif os(macOS)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.absoluteString, forType: .string)
            #endif
            Haptics.play(.tap)
            withMotion(.micro) { copied = true }
            resetTask?.cancel()
            resetTask = Task {
                try? await Task.sleep(nanoseconds: 900_000_000)
                guard !Task.isCancelled else { return }
                withMotion(.micro) { copied = false }
            }
        } label: {
            if iconOnly {
                iconOnlyLabel
            } else {
                // Keep both localized labels in layout so acknowledgement cannot
                // resize the button or its surrounding metadata row.
                ZStack {
                    Label("Copied", systemImage: "checkmark")
                        .foregroundStyle(.green)
                        .opacity(copied ? 1 : 0)
                        .accessibilityHidden(!copied)
                    Label("Copy URL", systemImage: "doc.on.doc")
                        .opacity(copied ? 0 : 1)
                        .accessibilityHidden(copied)
                }
            }
        }
        .modifier(CopyURLButtonStyleModifier(iconOnly: iconOnly))
        .motion(.micro, value: copied)
        .help(copied ? Text("Copied") : Text("Copy URL"))
        .accessibilityLabel(copied ? Text("Copied") : Text("Copy URL"))
    }

    @ViewBuilder
    private var iconOnlyLabel: some View {
        let icons = ZStack {
            Image(systemName: "checkmark")
                .foregroundStyle(.green)
                .opacity(copied ? 1 : 0)
                .accessibilityHidden(!copied)
            Image(systemName: "doc.on.doc")
                .foregroundStyle(.primary)
                .opacity(copied ? 0 : 1)
                .accessibilityHidden(copied)
        }
        .font(.footnote.weight(.medium))

        if #available(iOS 26.0, macOS 26.0, *) {
            icons
                .frame(width: 20, height: 20)
        } else {
            icons
                .frame(width: 28, height: 28)
                .background(Circle().fill(Color.primary.opacity(0.08)))
                .contentShape(Circle())
        }
    }
}

private struct CopyURLButtonStyleModifier: ViewModifier {
    let iconOnly: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if iconOnly {
            if #available(iOS 26.0, macOS 26.0, *) {
                content
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
            } else {
                content
                    .buttonStyle(.plain)
                    .noFocusRingCompat()
            }
        } else {
            content.buttonStyle(.bordered).controlSize(.small)
        }
    }
}

/// Source URL row with an inline icon-only copy button placed to the right of the URL.
struct InfoURLMetadataRow: View {
    var title: LocalizedStringKey = "Source URL"
    let url: URL
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .center, spacing: 8) {
                Button { openURL(url) } label: {
                    Text(verbatim: url.absoluteString)
                        .foregroundStyle(Color.accentColor)
                        .multilineTextAlignment(.leading)
                }
                .buttonStyle(.plain)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

                CopyURLButton(url: url, iconOnly: true)
            }
        }
        .font(.callout)
    }
}

/// Automatic Updates toggle row styled to live inside `InfoMetadataList`.
struct InfoAutomaticUpdatesRow: View {
    let isOn: Bool
    let description: LocalizedStringKey?
    let onChange: (Bool) -> Void

    init(
        isOn: Bool,
        description: LocalizedStringKey?,
        onChange: @escaping (Bool) -> Void
    ) {
        self.isOn = isOn
        self.description = description
        self.onChange = onChange
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: Binding(get: { isOn }, set: onChange)) {
                Text("Automatic Updates")
                    .font(.callout)
                    .foregroundStyle(.primary)
            }
            .settingsSwitch()

            if let description {
                Text(description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

enum InfoMetadataValueStyle: Equatable {
    case plain
    case typeBadge
    case statusBadge(Color)
}

struct InfoTypeBadge: View {
    let text: String
    var tint: Color? = nil

    var body: some View {
        Text(verbatim: text)
            .font(.callout.weight(.medium))
            .foregroundStyle(tint ?? .primary)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill((tint ?? Color.secondary).opacity(tint == nil ? 0.18 : 0.16))
            )
    }
}

/// A grouped metadata container shared by filter and userscript info views.
struct InfoMetadataList<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        _VariadicView.Tree(Rows()) { content() }
            .background(Color.groupFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private struct Rows: _VariadicView_UnaryViewRoot {
        func body(children: _VariadicView.Children) -> some View {
            VStack(spacing: 0) {
                ForEach(children) { child in
                    child
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    if child.id != children.last?.id {
                        Divider().padding(.leading, 14).padding(.trailing, 14)
                    }
                }
            }
        }
    }
}

extension InfoMetadataRow {
    /// Whether a remote source has been fetched, rendered as a tinted status badge (#1189).
    static func downloadStatus(_ isDownloaded: Bool) -> InfoMetadataRow {
        InfoMetadataRow(
            title: "Status",
            value: NSLocalizedString(isDownloaded ? "Downloaded" : "Not Downloaded", comment: "Info status"),
            valueStyle: .statusBadge(isDownloaded ? .green : .red)
        )
    }
}

struct InfoMetadataRow: View {
    let title: LocalizedStringKey
    let value: String
    var url: URL? = nil
    var color: Color = .primary
    var valueStyle: InfoMetadataValueStyle = .plain

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.openURL) private var openURL

    /// ViewThatFits drops a value under its title only when it doesn't fit
    /// beside it. A length cap stacked short credits that fit (#1088).
    private var shouldStack: Bool {
        dynamicTypeSize.isAccessibilitySize
    }

    var body: some View {
        Group {
            if shouldStack {
                stackedLayout
            } else if #available(macOS 13.0, iOS 16.0, *) {
                ViewThatFits(in: .horizontal) {
                    inlineLayout
                    stackedLayout
                }
            } else {
                stackedLayout
            }
        }
        .font(.callout)
    }

    private var inlineLayout: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            titleLabel.fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 8)
            valueLabel.fixedSize(horizontal: true, vertical: false)
        }
    }

    private var stackedLayout: some View {
        VStack(alignment: .leading, spacing: 2) {
            titleLabel
            valueLabel
        }
    }

    private var titleLabel: some View {
        Text(title)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var valueLabel: some View {
        Group {
            if let url {
                Button { openURL(url) } label: {
                    Text(verbatim: value)
                        .foregroundStyle(Color.accentColor)
                        .multilineTextAlignment(.leading)
                }
                .buttonStyle(.plain)
            } else if valueStyle == .typeBadge {
                InfoTypeBadge(text: value)
            } else if case .statusBadge(let tint) = valueStyle {
                InfoTypeBadge(text: value, tint: tint)
            } else {
                Text(verbatim: value).foregroundStyle(color)
            }
        }
        .multilineTextAlignment(.leading)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
    }
}

#if os(macOS)
/// Sizes to its content up to a cap in the first layout pass. A measured
/// height fed back through state reached the popover a frame late, so AppKit
/// opened it at a placeholder size and slid it diagonally to refit (#916).
struct InfoContentScrollView<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        ScrollView { content() }
            .scrollBounceAlwaysCompat()
            .infoPopoverHeightCap()
    }
}

extension View {
    func infoPopoverHeightCap() -> some View {
        frame(maxHeight: 640).fixedSize(horizontal: false, vertical: true)
    }
}
#endif
