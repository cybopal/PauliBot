import SwiftUI

/// Shared settings rows keep labels aligned when controls wrap in narrow windows.
enum PreferencesStyle {
    static func canvas(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? hudColor(0x1c1c1e) : hudColor(0xf8f8f9)
    }
    static func surface(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? hudColor(0x28282b) : .white
    }
}

struct PreferenceGroup<Content: View>: View {
    let title: String?
    let content: Content
    @Environment(\.colorScheme) private var scheme

    init(_ title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let title {
                Text(title).clientText(.action).foregroundStyle(.secondary)
                    .padding(.leading, 3).accessibilityAddTraits(.isHeader)
            }
            VStack(alignment: .leading, spacing: 0) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(PreferencesStyle.surface(scheme), in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.primary.opacity(0.08)).allowsHitTesting(false))
        }
    }
}

struct PreferenceDivider: View {
    var body: some View {
        Rectangle().fill(.primary.opacity(0.075)).frame(height: 1)
            .padding(.leading, 48).padding(.trailing, 16).accessibilityHidden(true)
    }
}

struct PreferenceRow<Accessory: View>: View {
    let title: String
    let icon: String
    let detail: String?
    let singleLineDetail: Bool
    let accessory: Accessory

    init(_ title: String, icon: String, detail: String? = nil, singleLineDetail: Bool = false, @ViewBuilder accessory: () -> Accessory) {
        self.title = title
        self.icon = icon
        self.detail = detail
        self.singleLineDetail = singleLineDetail
        self.accessory = accessory()
    }

    private var labels: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).clientText(.button).lineLimit(1).fixedSize()
            if let detail {
                Text(detail).clientText(.caption).foregroundStyle(.secondary)
                    .lineLimit(singleLineDetail ? 1 : nil).truncationMode(.middle)
                    .allowsTightening(singleLineDetail).minimumScaleFactor(singleLineDetail ? 0.92 : 1)
                    .help(detail)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(.primary.opacity(0.68)).frame(width: 20)
                .accessibilityHidden(true)
            PreferenceLayout {
                labels
                VStack(spacing: 0) { accessory }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .frame(minHeight: 54)
    }
}

/// Measure the title and control before wrapping. Let the description use the remaining width.
/// Preserve the native shortcut recorder and its focus across window resizes.
private struct PreferenceLayout: Layout {
    private func measure(_ width: CGFloat?, _ items: Subviews) -> (size: CGSize, field: CGSize, stacked: Bool) {
        let intrinsic = items[1].sizeThatFits(.unspecified)
        let natural = (width?.isFinite == true ? width : nil) ?? (items[0].sizeThatFits(.unspecified).width + 12 + intrinsic.width)
        // Wrap below the title only when the control no longer fits at its minimum readable width.
        let available = max(0, natural - 12 - 84)
        var control = intrinsic
        if control.width > available {
            control = items[1].sizeThatFits(ProposedViewSize(width: available, height: nil))
        }
        let remaining = natural - control.width - 12
        let labels = items[0].sizeThatFits(ProposedViewSize(width: max(0, remaining), height: nil))
        let stacked = control.width > available || labels.width > remaining + 0.5
        if stacked {
            control = items[1].sizeThatFits(ProposedViewSize(width: min(natural, intrinsic.width), height: nil))
        }
        let height = stacked
            ? items[0].sizeThatFits(ProposedViewSize(width: natural, height: nil)).height + 7 + control.height
            : max(labels.height, control.height)
        return (CGSize(width: natural, height: height), control, stacked)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        measure(proposal.width, subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (_, field, stacked) = measure(bounds.width, subviews)
        let labelWidth = stacked ? bounds.width : max(0, bounds.width - field.width - 12)
        subviews[0].place(at: CGPoint(x: bounds.minX, y: stacked ? bounds.minY : bounds.midY),
                          anchor: stacked ? .topLeading : .leading,
                          proposal: ProposedViewSize(width: labelWidth, height: nil))
        subviews[1].place(at: CGPoint(x: stacked ? bounds.minX : bounds.maxX, y: stacked ? bounds.maxY : bounds.midY),
                          anchor: stacked ? .bottomLeading : .trailing, proposal: ProposedViewSize(field))
    }
}

struct PreferenceSwitch: View {
    let title: String
    @Binding var isOn: Bool
    @Environment(\.accessibilityReduceMotion) private var reducedMotion

    var body: some View {
        Button { isOn.toggle() } label: {
            Capsule()
                .fill(isOn ? hudColor(0x216cf3) : Color.secondary.opacity(0.36))
                .frame(width: 34, height: 20)
                .overlay(alignment: isOn ? .trailing : .leading) {
                    Circle().fill(.white).frame(width: 16, height: 16)
                        .shadow(color: .black.opacity(0.15), radius: 1, y: 1)
                        .padding(2)
                }
                .animation(reducedMotion ? nil : .easeOut(duration: 0.14), value: isOn)
                .frame(height: 30).contentShape(Rectangle()).hoverEmphasis()
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation { Toggle(title, isOn: $isOn).toggleStyle(.switch) }
    }
}

struct PreferenceMenu<Items: View>: View {
    let title: String
    let value: String
    @ViewBuilder let items: () -> Items

    var body: some View {
        Menu(content: items) {
            HStack(spacing: 8) {
                Text(verbatim: value).lineLimit(1).truncationMode(.middle)
                    .clientText(.action)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 9).frame(height: 30)
            .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle()).hoverTint()
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .fixedSize(horizontal: false, vertical: true)
        .frame(minWidth: 86, maxWidth: 248, alignment: .trailing)
        .accessibilityLabel(title).accessibilityValue(value)
        .help(value)
    }
}
