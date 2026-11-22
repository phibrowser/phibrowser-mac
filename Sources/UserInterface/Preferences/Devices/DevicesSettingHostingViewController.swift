import Cocoa
import SwiftUI

/// Settings → Sync. On the data core's integration branch (step A2,
/// docs/phi-data-core.md, "The legacy key layer is not built") the pane shows
/// the core's sync state (`DataCoreSyncPaneView`) and builds nothing of the
/// legacy key layer: no unlock, no device list, no approval, removal, reset or
/// reconfiguration, no setup wizard. The legacy pane (`DevicesSettingView`,
/// `DevicesSettingViewModel`, `DevicesRemoveDeviceModel`) stays in the tree,
/// unused, until the legacy key code is removed (step A9).
final class DevicesSettingHostingViewController: NSViewController {
    private let model = DataCoreSyncPaneModel()

    override func loadView() {
        view = NSView()
        view.wantsLayer = true
        view.phiLayer?.setBackgroundColor(PhiPreferences.fixedWindowBackground)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let host = ThemedHostingController(rootView: DataCoreSyncPaneView(model: model))
        host.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(host)
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
    }
}
