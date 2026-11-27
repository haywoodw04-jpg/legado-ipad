import SwiftUI
import UIKit

/// Lightweight main-actor bridge allowing hardware keyboard commands to trigger
/// page turns on either the paginated text reader or the continuous scroll reader.
@MainActor
final class ReaderPageCommandBridge: ObservableObject {
    var onTurnPage: ((Int) -> Void)?

    func turnPage(_ direction: Int) {
        onTurnPage?(direction)
    }
}

/// Captures hardware keyboard page-turn keys (`←`, `→`, `↑`, `↓`, `Space`) while
/// actively reading, automatically yielding whenever text inputs or modal sheets are active.
struct ReaderKeyCommandHost: UIViewControllerRepresentable {
    let isEnabled: Bool
    let onPreviousPage: () -> Void
    let onNextPage: () -> Void

    func makeUIViewController(context: Context) -> ReaderKeyCommandController {
        let controller = ReaderKeyCommandController()
        controller.update(isEnabled: isEnabled, onPreviousPage: onPreviousPage, onNextPage: onNextPage)
        return controller
    }

    func updateUIViewController(_ controller: ReaderKeyCommandController, context: Context) {
        controller.update(isEnabled: isEnabled, onPreviousPage: onPreviousPage, onNextPage: onNextPage)
    }

    static func dismantleUIViewController(_ controller: ReaderKeyCommandController, coordinator: ()) {
        controller.disableAndResign()
    }
}

@MainActor
final class ReaderKeyCommandController: UIViewController {
    private var isShortcutEnabled = false
    private var onPreviousPage: (() -> Void)?
    private var onNextPage: (() -> Void)?

    override func loadView() {
        let hostView = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        hostView.backgroundColor = .clear
        hostView.isUserInteractionEnabled = false
        view = hostView
    }

    override var canBecomeFirstResponder: Bool {
        canAcceptShortcuts
    }

    override var keyCommands: [UIKeyCommand]? {
        guard canAcceptShortcuts else { return nil }
        let definitions: [(String, Selector, String)] = [
            (UIKeyCommand.inputLeftArrow, #selector(handlePreviousPage), "上一页"),
            (UIKeyCommand.inputUpArrow, #selector(handlePreviousPage), "上一页"),
            (UIKeyCommand.inputRightArrow, #selector(handleNextPage), "下一页"),
            (UIKeyCommand.inputDownArrow, #selector(handleNextPage), "下一页"),
            (" ", #selector(handleNextPage), "下一页")
        ]
        return definitions.map { input, action, title in
            let command = UIKeyCommand(input: input, modifierFlags: [], action: action)
            command.discoverabilityTitle = title
            command.wantsPriorityOverSystemBehavior = true
            return command
        }
    }

    func update(isEnabled: Bool, onPreviousPage: @escaping () -> Void, onNextPage: @escaping () -> Void) {
        self.isShortcutEnabled = isEnabled
        self.onPreviousPage = onPreviousPage
        self.onNextPage = onNextPage
        syncResponderState()
    }

    func disableAndResign() {
        isShortcutEnabled = false
        onPreviousPage = nil
        onNextPage = nil
        if isFirstResponder {
            resignFirstResponder()
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        syncResponderState()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if isFirstResponder {
            resignFirstResponder()
        }
    }

    private var canAcceptShortcuts: Bool {
        guard isShortcutEnabled,
              let window = viewIfLoaded?.window,
              !hasPresentedModal(),
              !Self.hasActiveEditableTextInput(in: window) else {
            return false
        }
        return true
    }

    private func syncResponderState() {
        if !canAcceptShortcuts {
            if isFirstResponder {
                resignFirstResponder()
            }
            return
        }
        guard !isFirstResponder else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.canAcceptShortcuts, !self.isFirstResponder else { return }
            _ = self.becomeFirstResponder()
        }
    }

    private func hasPresentedModal() -> Bool {
        if presentedViewController != nil { return true }
        var current: UIViewController? = self
        while let parent = current?.parent {
            if let presented = parent.presentedViewController, presented !== current {
                return true
            }
            current = parent
        }
        return false
    }

    private static func hasActiveEditableTextInput(in window: UIWindow) -> Bool {
        guard let responder = findFirstResponder(in: window) else { return false }
        if responder is UITextField || responder is UISearchBar {
            return true
        }
        if let textView = responder as? UITextView {
            return textView.isEditable
        }
        return false
    }

    private static func findFirstResponder(in view: UIView) -> UIView? {
        if view.isFirstResponder {
            return view
        }
        for subview in view.subviews {
            if let found = findFirstResponder(in: subview) {
                return found
            }
        }
        return nil
    }

    @objc private func handlePreviousPage() {
        guard canAcceptShortcuts else { return }
        onPreviousPage?()
    }

    @objc private func handleNextPage() {
        guard canAcceptShortcuts else { return }
        onNextPage?()
    }
}
