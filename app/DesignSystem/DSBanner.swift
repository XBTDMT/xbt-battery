import SwiftUI

/// #29 §4 / D5 `component.banner` — the single unified exception surface. A full-width tinted card:
/// a leading (hierarchical) SF Symbol + one sentence. Which exception occupies the one slot is decided by
/// `BannerArbiter` (BannerModel.swift); the winning exception supplies its own `symbol` / `tint` / `message`
/// here. The caller renders this only when a banner is active — it is silent (absent) when healthy.
///
/// QA round 1, wave D, pick 1C (ruled by the owner 2026-12-24, "Build all my picks"; knowledge/35-qa-visual-options.html
/// section 1): with an `action`, the WHOLE banner is the button, marked by a trailing accent "›" the way the notes
/// rows are, and the separate "Open settings" button is gone — the text gets the full width. Without one it shows
/// no "›" and is not a button. The 2-line cap is the caller's (spec 30 §14). Either way the full sentence is the
/// hover text and the VoiceOver label.
struct DSBanner: View {
    let symbol: String
    let message: String
    var tint: Color = DSColor.attention
    var action: (() -> Void)? = nil
    /// VoiceOver's hint when the banner is a button (where the click goes, e.g. "Opens Settings").
    var actionHint: String? = nil
    /// The hover text; nil = the sentence (wave D fix round 1: the stuck helper's banner adds its reset command).
    var hoverText: String? = nil
    /// A warning rather than a note: the card is tinted with `tint` (14 % fill, 35 % hairline) instead of the grey group
    /// fill. Mock differences, ruled by the owner 2026-12-25 (knowledge/35-mock-differences.html §1 B), as the mocks drew it.
    var warning: Bool = false

    var body: some View {
        if let action {
            Button(action: action) { card(clickable: true) }
                .buttonStyle(.plain)
                .help(hoverText ?? message)    // QA round 1, H1: the full sentence on hover
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(hoverText ?? message)   // wave E, F6: the full sentence when the banner is short
                .accessibilityHint(actionHint ?? "")
                .accessibilityAddTraits(.isButton)
        } else {
            card(clickable: false)
                .help(hoverText ?? message)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(hoverText ?? message)
        }
    }

    private func card(clickable: Bool) -> some View {
        HStack(alignment: .center, spacing: DSMetric.space2) {
            HStack(alignment: .firstTextBaseline, spacing: DSMetric.space2) {
                Image(systemName: symbol)
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(tint)
                Text(message)
                    .font(DSType.body)
                    .foregroundStyle(DSColor.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if clickable {
                // The mock's `.lk` chevron: accent, 15 pt, like the notes rows' "›". Wave E (VM live test 2026-12-24,
                // F6): semibold, so it reads at the same contrast as the other accent chevrons on the banner's tinted
                // fill — the regular-weight glyph was a faint hairline there.
                Text("›").font(.system(size: 15, weight: .semibold)).foregroundStyle(DSColor.accent)
                    .lineLimit(1).fixedSize()
            }
        }
        .padding(DSMetric.groupPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(warning ? AnyShapeStyle(tint.opacity(0.14)) : AnyShapeStyle(DSFill.group),
                    in: RoundedRectangle(cornerRadius: DSMetric.radiusGroup, style: .continuous))
        .overlay {
            if warning {
                RoundedRectangle(cornerRadius: DSMetric.radiusGroup, style: .continuous)
                    .strokeBorder(tint.opacity(0.35), lineWidth: 1)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: DSMetric.radiusGroup, style: .continuous))
    }
}
