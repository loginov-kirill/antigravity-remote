import UIKit

/// Asks before a link from outside the app changes which Mac the app talks to.
///
/// UIKit on purpose: the link can arrive on top of any sheet, and a SwiftUI alert on the root view
/// does not show while a sheet is open.
@MainActor
final class PairingConfirmationPresenter {
    private struct Question {
        let plan: PairingPlan
        let onConfirm: () -> Void
    }

    private var question: Question?
    private weak var alert: UIAlertController?

    /// One tap on a link can reach the app through several delegate callbacks, so the same plan is
    /// only asked once.
    func present(_ plan: PairingPlan, onConfirm: @escaping () -> Void) {
        if question?.plan == plan {
            showIfWaiting()
            return
        }
        question = Question(plan: plan, onConfirm: onConfirm)
        if let shown = alert, shown.presentingViewController != nil {
            shown.dismiss(animated: false) { [weak self] in self?.showIfWaiting() }
        } else {
            showIfWaiting()
        }
    }

    /// Called again when the scene becomes active, because a cold launch delivers the link first.
    func showIfWaiting(attemptsLeft: Int = 10) {
        guard let question, alert?.presentingViewController == nil else { return }
        guard let top = Self.topViewController() else {
            guard attemptsLeft > 0 else { return }
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 300_000_000)
                self?.showIfWaiting(attemptsLeft: attemptsLeft - 1)
            }
            return
        }
        let next = UIAlertController(
            title: question.plan.confirmationTitle,
            message: question.plan.confirmationMessage,
            preferredStyle: .alert
        )
        next.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in
            self?.question = nil
        })
        next.addAction(UIAlertAction(title: "Connect", style: .default) { [weak self] _ in
            self?.question = nil
            question.onConfirm()
        })
        alert = next
        top.present(next, animated: true)
    }

    /// `nil` while no scene is active or a transition is running.
    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }),
              var top = (scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first)?.rootViewController else {
            return nil
        }
        while let presented = top.presentedViewController { top = presented }
        return top.isBeingDismissed || top.isBeingPresented ? nil : top
    }
}
