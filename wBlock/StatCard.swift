//
//  StatCard.swift
//  wBlock
//
//  Created by Alexander Skula on 5/24/25.
//

import SwiftUI

/// Equal-width summary row shared across platforms; each card takes an equal
/// share of the available width as a rounded rectangle (#1170).
struct StatsCardsView<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: 12) { content }
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct StatCard: View {
    struct Meter {
        let fraction: Double
        let color: Color
        let opacity: Double

        init(fraction: Double, color: Color, opacity: Double = 1) {
            self.fraction = fraction
            self.color = color
            self.opacity = opacity
        }
    }

    let title: String
    let value: String
    let icon: String
    let valueColor: Color
    /// Draws the row chevron after the title so a tappable card reads as one,
    /// and stands apart from the static cards beside it.
    let showsDisclosure: Bool
    let warningColor: Color?
    let meter: Meter?
    let isActive: Bool

    init(
        title: String,
        value: String,
        icon: String,
        valueColor: Color = .primary,
        showsDisclosure: Bool = false,
        warningColor: Color? = nil,
        meter: Meter? = nil,
        isActive: Bool = false
    ) {
        self.title = title
        self.value = value
        self.icon = icon
        self.valueColor = valueColor
        self.showsDisclosure = showsDisclosure
        self.warningColor = warningColor
        self.meter = meter
        self.isActive = isActive
    }

    var body: some View {
        let cardShape = RoundedRectangle(cornerRadius: DesignRadius.card, style: .continuous)

        HStack(spacing: 10) {
            Image(systemName: icon)
                .scaledSystemFont(size: 22, relativeTo: .title2)
                .foregroundStyle(isActive ? Color.accentColor : valueColor)
                .frame(width: 30)
                .symbolRenderingMode(.hierarchical)

            VStack(alignment: .leading, spacing: 4) {
                ZStack(alignment: .leading) {
                    Text("A")
                        .font(.subheadline)
                        .hidden()
                        .accessibilityHidden(true)
                    HStack(spacing: 4) {
                        Text(LocalizedStringKey({
                            #if os(iOS)
                            switch title {
                            case "Next Update": "Updates"
                            case "iCloud Sync": "iCloud"
                            default: title
                            }
                            #else
                            title
                            #endif
                        }()))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                        if showsDisclosure {
                            RowDisclosureChevron()
                        }
                        if let warningColor {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption2)
                                .foregroundStyle(warningColor)
                        }
                    }
                }

                ZStack(alignment: .leading) {
                    Text("0")
                        .font(.title2.monospacedDigit())
                        .fontWeight(.semibold)
                        .hidden()
                        .accessibilityHidden(true)
                    Text(value)
                        .font(.title2.monospacedDigit())
                        .fontWeight(.semibold)
                        .foregroundStyle(valueColor)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .minimumScaleFactor(0.6)
                        .allowsTightening(true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.top, 12)
        .padding(.bottom, 14)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) {
            if let meter {
                RuleTypeCapacityBar(
                    fraction: meter.fraction,
                    color: meter.color,
                    opacity: meter.opacity
                )
                .frame(height: 3.5)
                .padding(.leading, 56)
                .padding(.trailing, 16)
                .padding(.bottom, 5)
            }
        }
        .background {
            ZStack {
                #if os(iOS)
                cardShape.fill(Color(UIColor.secondarySystemGroupedBackground))
                #else
                cardShape.fill(Color.groupFill)
                #endif
                if isActive {
                    cardShape.fill(Color.accentColor.opacity(0.10))
                    cardShape.strokeBorder(Color.accentColor.opacity(0.45), lineWidth: 1)
                }
            }
        }
        .contentShape(cardShape)
    }
}
