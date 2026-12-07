import SwiftUI

// The pieces every screen shares, so the iPhone app looks like the Mac app's Settings:
// a leading icon, a short title with one line beneath, a status badge, and a service's
// circle icon and header card.

/// A symbol in a small tinted rounded square, as in Settings.
struct SettingsIcon: View {
    let symbol: String
    var color: Color = .accentColor
    @ScaledMetric(relativeTo: .body) private var scaledSize: CGFloat = 29
    private var fixedSize: CGFloat?

    init(symbol: String, color: Color = .accentColor, size: CGFloat? = nil) {
        self.symbol = symbol
        self.color = color
        self.fixedSize = size
    }

    var body: some View {
        let size = fixedSize ?? scaledSize
        Image(systemName: symbol)
            .font(.system(size: size * 0.5, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(color.gradient, in: RoundedRectangle(cornerRadius: size * 0.225, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// A service's symbol in a colored circle, as the Mac app's menu and sidebar show it.
/// A service that is off is gray.
struct ServiceIcon: View {
    let symbol: String
    let color: Color
    var isOn = true
    @ScaledMetric(relativeTo: .body) private var scaledSize: CGFloat = 29
    private var fixedSize: CGFloat?

    init(symbol: String, color: Color, isOn: Bool = true, size: CGFloat? = nil) {
        self.symbol = symbol
        self.color = color
        self.isOn = isOn
        self.fixedSize = size
    }

    var body: some View {
        let size = fixedSize ?? scaledSize
        Image(systemName: symbol)
            .resizable()
            .scaledToFit()
            .foregroundStyle(.white)
            .padding(size * 0.22)
            .frame(width: size, height: size)
            .background((isOn ? color : .gray).gradient, in: Circle())
            .animation(.default, value: isOn)
            .accessibilityHidden(true)
    }
}

/// The label of a row: an icon, a title, and a short line beneath.
struct RowLabel<Icon: View>: View {
    let title: String
    var subtitle: String?
    @ViewBuilder var icon: () -> Icon

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                if let subtitle {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        // An address or a path keeps both ends. A sentence keeps its start.
                        .truncationMode(subtitle.contains("/") ? .middle : .tail)
                }
            }
        } icon: {
            icon()
        }
        .labelStyle(SettingsRowLabelStyle())
        .accessibilityElement(children: .combine)
    }
}

/// Lines the title up with the icon's center, the way Settings does, at every text size.
private struct SettingsRowLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 14) {
            configuration.icon
            configuration.title
        }
    }
}

/// A short status in a capsule.
struct StatusBadge: View {
    enum Kind {
        case good, attention, neutral, bad

        var color: Color {
            switch self {
            case .good: .green
            case .attention: .orange
            case .neutral: .secondary
            case .bad: .red
            }
        }
    }

    let text: String
    var kind: Kind = .neutral
    var symbol: String?

    var body: some View {
        HStack(spacing: 3) {
            if let symbol {
                Image(systemName: symbol)
            }
            Text(text)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(kind.color)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(kind.color.opacity(0.14), in: Capsule())
        .fixedSize()
    }
}

/// The card at the top of a service's page: its circle icon, its name, what it does, and its switch.
/// The Mac app opens every service pane with the same card.
struct ServiceHeader<Accessory: View>: View {
    let symbol: String
    let color: Color
    let title: String
    let summary: String
    var isOn = true
    @ViewBuilder var accessory: () -> Accessory
    @ScaledMetric(relativeTo: .title) private var iconSize: CGFloat = 44
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        ServiceIcon(symbol: symbol, color: color, isOn: isOn, size: iconSize)
                        Spacer(minLength: 0)
                        accessory()
                    }
                    text
                }
            } else {
                HStack(spacing: 14) {
                    ServiceIcon(symbol: symbol, color: color, isOn: isOn, size: iconSize)
                    text.frame(maxWidth: .infinity, alignment: .leading)
                    accessory()
                }
            }
        }
        .padding(.vertical, 6)
    }

    private var text: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text(summary)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

extension ServiceHeader where Accessory == EmptyView {
    init(symbol: String, color: Color, title: String, summary: String, isOn: Bool = true) {
        self.init(symbol: symbol, color: color, title: title, summary: summary, isOn: isOn) { EmptyView() }
    }
}

/// A single centered symbol and one line, for a list with nothing in it.
struct EmptyRow: View {
    let symbol: String
    let text: String

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.title2)
                .foregroundStyle(.tertiary)
            Text(text)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
    }
}
