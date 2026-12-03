import SwiftUI
import wBlockCoreService

/// Inline Fallbacks tab content shown inside `FilterInfoView` (#1189).
struct FilterFallbacksContent: View {
    let filter: FilterList
    let urls: [URL]
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            InfoMetadataList {
                InfoURLMetadataRow(title: "Source URL", url: filter.url)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(urls.isEmpty
                     ? "No fallback URLs are configured for this list."
                     : "If the source URL fails, wBlock tries these URLs in order.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !urls.isEmpty {
                    InfoMetadataList {
                        ForEach(Array(urls.enumerated()), id: \.element) { index, url in
                            fallbackRow(number: index + 1, url: url)
                        }
                    }
                }
            }
        }
    }

    private func fallbackRow(number: Int, url: URL) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Text(verbatim: "\(number)")
                .monospacedDigit()
                .foregroundStyle(.secondary)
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
        .font(.callout)
    }
}
