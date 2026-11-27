import SwiftUI
import UIKit

/// Invisible first responder that captures hardware-keyboard presses and software-keyboard typing.
/// The on-screen keyboard only appears when `showSoftwareKeyboard` is true. Special keys are
/// shown by SwiftUI (see `ModifierBar`) rather than as an input accessory view, so they take part
/// in layout and don't cover the picture.
struct KeyboardCapture: UIViewRepresentable {
    var showSoftwareKeyboard: Bool
    var onKey: (UInt32, Bool) -> Void          // hardware keys: keysym, down
    var onText: (String) -> Void               // software keyboard text
    var onBackspace: () -> Void

    func makeUIView(context: Context) -> CaptureView {
        let v = CaptureView()
        v.backgroundColor = .clear
        v.isUserInteractionEnabled = false
        return v
    }

    func updateUIView(_ v: CaptureView, context: Context) {
        v.onKey = onKey
        v.onText = onText
        v.onBackspace = onBackspace
        v.setSoftwareKeyboard(visible: showSoftwareKeyboard)
        DispatchQueue.main.async { if !v.isFirstResponder { v.becomeFirstResponder() } }
    }

    final class CaptureView: UIView, UIKeyInput {
        var onKey: ((UInt32, Bool) -> Void)?
        var onText: ((String) -> Void)?
        var onBackspace: (() -> Void)?
        private let emptyInput = UIView(frame: .zero)
        private var softwareVisible = false

        override var canBecomeFirstResponder: Bool { true }
        override var inputView: UIView? { softwareVisible ? nil : emptyInput }

        // Suppress the predictive bar / autocorrect.
        var autocorrectionType: UITextAutocorrectionType = .no
        var autocapitalizationType: UITextAutocapitalizationType = .none
        var spellCheckingType: UITextSpellCheckingType = .no
        var smartQuotesType: UITextSmartQuotesType = .no
        var smartDashesType: UITextSmartDashesType = .no
        var keyboardType: UIKeyboardType = .asciiCapable

        func setSoftwareKeyboard(visible: Bool) {
            guard visible != softwareVisible else { return }
            softwareVisible = visible
            if isFirstResponder { reloadInputViews() }
        }

        /// iPadOS keeps ⌘Space for its own Spotlight. Claim it so it goes to the Mac. ⌘ itself is
        /// already down on the Mac from `pressesBegan`, so only Space is sent here.
        override var keyCommands: [UIKeyCommand]? {
            let spotlight = UIKeyCommand(input: " ", modifierFlags: .command, action: #selector(commandSpace))
            spotlight.wantsPriorityOverSystemBehavior = true
            return [spotlight]
        }

        @objc private func commandSpace() {
            onKey?(Keysym.space, true)
            onKey?(Keysym.space, false)
        }

        // UIKeyInput (software keyboard). Hardware presses are handled below and not forwarded here.
        var hasText: Bool { true }
        func insertText(_ text: String) { onText?(text) }
        func deleteBackward() { onBackspace?() }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            var unhandled = Set<UIPress>()
            for p in presses {
                if let key = p.key, let sym = Keysym.forHID(key.keyCode) { onKey?(sym, true) } else { unhandled.insert(p) }
            }
            if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
        }

        override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            var unhandled = Set<UIPress>()
            for p in presses {
                if let key = p.key, let sym = Keysym.forHID(key.keyCode) { onKey?(sym, false) } else { unhandled.insert(p) }
            }
            if !unhandled.isEmpty { super.pressesEnded(unhandled, with: event) }
        }

        override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            for p in presses { if let key = p.key, let sym = Keysym.forHID(key.keyCode) { onKey?(sym, false) } }
            super.pressesCancelled(presses, with: event)
        }
    }
}
