import SwiftUI
import UIKit

/// Read-only bounded preview for a very large file (issue #189).
///
/// SwiftUI `Text` rendered a blank canvas for the 512 KB / thousands-of-
/// lines preview bound produced by `LargeFileLoader` on iOS 27, even
/// though the string and accessibility value were present. A non-editable
/// `UITextView` lays the same bounded string out with TextKit, keeps
/// native scrolling and text selection, and never creates an editing
/// buffer for the file on disk.
struct LargeFilePreviewView: UIViewRepresentable {
    let text: String
    let font: UIFont
    let textColor: UIColor

    func makeUIView(context: Context) -> UITextView {
        Self.makeTextView(text: text, font: font, textColor: textColor)
    }

    func updateUIView(_ view: UITextView, context: Context) {
        if view.text != text {
            view.text = text
        }
        view.font = font
        view.textColor = textColor
    }

    static func makeTextView(
        text: String,
        font: UIFont,
        textColor: UIColor
    ) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = true
        view.alwaysBounceVertical = true
        view.backgroundColor = .clear
        view.textColor = textColor
        view.font = font
        view.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        view.textContainer.lineFragmentPadding = 0
        view.adjustsFontForContentSizeCategory = false
        view.text = text
        view.accessibilityIdentifier = "largeFilePreviewText"
        return view
    }
}
