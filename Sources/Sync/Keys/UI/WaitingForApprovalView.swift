import SwiftUI

/// Shown on a new device while it waits for another device to approve the join.
/// Displays the verification code the user compares against the approving device.
struct WaitingForApprovalView: View {
    @ObservedObject var viewModel: KeyLayerViewModel
    let code: String
    let deadline: Date

    var body: some View {
        VStack(spacing: 24) {
            ProgressView()

            Text(NSLocalizedString("sync.setup.waiting.title", value: "Waiting for approval", comment: "Sync setup - title while waiting for another device to approve this one"))
                .font(.title2.bold())
                .themedForeground(.textPrimaryStrong)

            Text(NSLocalizedString(
                "sync.setup.approvalInstructions", value: "On an authorized device, open Settings → Sync and approve this request. Make sure this code matches:",
                comment: "Instructions for approving another device"))
                .font(.body)
                .themedForeground(.textPrimary)
                .multilineTextAlignment(.center)

            VerificationCodeText(code: code)

            HStack(spacing: 4) {
                Text(NSLocalizedString("sync.setup.expiresIn", value: "Expires in", comment: "Approval request time remaining prefix"))
                Text(deadline, style: .timer).monospacedDigit()
            }
            .font(.callout)
            .themedForeground(.textPrimary)

            if let error = viewModel.inputError {
                Text(error).font(.callout).foregroundColor(.red)
            }
            Button(NSLocalizedString("sync.setup.useRecovery", value: "Use a recovery code", comment: "Switch from approval to recovery code")) { viewModel.showRecoveryEntry() }
            Button(NSLocalizedString("sync.setup.waiting.cancel", value: "Cancel", comment: "Sync setup - button that cancels the pending join request")) { viewModel.cancelJoin() }
                .buttonStyle(.bordered)
        }
        .padding(32)
        .frame(minWidth: 360)
    }
}

/// A join verification code as both Macs show it: the ordinary join's waiting page, and a
/// start-over request's waiting and ready pages and Settings row (docs/sync.md). `compact` is
/// the Settings row's size.
struct VerificationCodeText: View {
    let code: String
    var compact = false

    var body: some View {
        // Deliberately not selectable (no `.textSelection` modifier): it
        // installs an NSTextView whose mouse-tracking loop is orphaned when the polled
        // phase change tears this view (and its window) down mid-drag,
        // hanging the main thread. The code is compared by eye, so there is
        // nothing to copy.
        Text(code)
            .font(.system(compact ? .title3 : .title, design: .monospaced))
            .padding(compact ? 8 : 16)
            .frame(maxWidth: .infinity)
            .background(Color(nsColor: .textBackgroundColor))
            .cornerRadius(8)
    }
}

#if DEBUG
#Preview("Waiting For Approval") {
    WaitingForApprovalView(viewModel: KeyLayerViewModel.preview(), code: "K7QP-3M2A", deadline: Date().addingTimeInterval(900))
}
#endif
