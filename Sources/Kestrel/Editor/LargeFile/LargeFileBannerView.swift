import SwiftUI

/// Banner explaining that a large (or memory-escalated) file opened in
/// a degraded mode, and exactly which features are paused for it
/// (issue #13). All wording comes from `LargeFileAssessment`, so the
/// text is unit-tested; this view only presents it.
///
/// Accessibility: system text styles (Dynamic Type scales with the
/// user's setting), the icon is decorative, and the whole banner is
/// one combined VoiceOver element reading the assessment's
/// `accessibilityLabel`. The dismiss button — which only hides the
/// banner, never restores features — has its own label.
public struct LargeFileBannerView: View {
    public let assessment: LargeFileAssessment
    public var onDismiss: (() -> Void)?

    public init(assessment: LargeFileAssessment, onDismiss: (() -> Void)? = nil) {
        self.assessment = assessment
        self.onDismiss = onDismiss
    }

    public var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(assessment.bannerTitle)
                    .font(.callout.weight(.semibold))
                Text(assessment.bannerDetail)
                    .font(.callout)
                if !assessment.pausedFeatures.isEmpty {
                    Text("Paused: \(assessment.pausedFeatures.joined(separator: ", "))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // Combine only the explanatory text so VoiceOver reads one
            // announcement; the dismiss button stays its own element.
            .accessibilityElement(children: .combine)
            .accessibilityLabel(assessment.accessibilityLabel)
            .accessibilityAddTraits(.isStaticText)
            if let onDismiss {
                Button {
                    onDismiss()
                } label: {
                    Image(systemName: "xmark")
                        // 44pt hit target (issue #5): the bare glyph
                        // is ~14pt and fails the hit-region audit.
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss large file notice")
                .accessibilityHint("Hides this banner. Paused features stay paused for this file.")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.16))
        .accessibilityIdentifier("largeFileBanner")
    }
}
