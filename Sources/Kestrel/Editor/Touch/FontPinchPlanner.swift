import Foundation

/// Pure math behind two-finger pinch-to-change-font-size
/// (issue #45): `UIPinchGestureRecognizer` scale relative to the
/// gesture's base size, clamped into the settings' supported
/// range. The view glue (`MetalEditorView+Touch`) captures the
/// base on `.began`, feeds every `.changed` scale here, and
/// writes the result through `EditorSettingsStore.setFontSize`;
/// this type owns only the arithmetic so it is unit-tested
/// without a gesture.
public enum FontPinchPlanner {
    /// Font size for a pinch `scale` (current spacing / initial
    /// spacing) from `baseSize`. Returns nil for a non-positive or
    /// non-finite scale (a recognizer reporting garbage mid-gesture
    /// must not resize the editor); the result is clamped to
    /// `EditorSettings`' supported range.
    public static func size(baseSize: Double, scale: Double) -> Double? {
        guard scale.isFinite, scale > 0, baseSize.isFinite else { return nil }
        return EditorSettings.clampedFontSize(baseSize * scale)
    }

    /// Whether `size` is far enough from `lastEmitted` to be worth
    /// writing through the settings store (and relayouting the
    /// editor for) during a pinch: half a point, so a steady hold
    /// does not repaint at gesture-event rate while the size still
    /// tracks the fingers continuously.
    public static func shouldEmit(size: Double, lastEmitted: Double?) -> Bool {
        guard let lastEmitted else { return true }
        return abs(size - lastEmitted) >= 0.5
    }
}
