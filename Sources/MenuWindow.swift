import AppKit

/// A status menu can return focus to the previous app when tracking ends.
final class HDMIMenuWindow: NSWindow {
    func presentFromMenu() {
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        RunLoop.main.perform(inModes: [.default]) { [weak self] in
            guard let self else { return }
            if self.isMiniaturized { self.deminiaturize(nil) }
            NSApp.activate(ignoringOtherApps: true)
            self.level = .floating
            self.makeKeyAndOrderFront(nil)
            self.orderFrontRegardless()
        }
    }

    override func resignKey() {
        super.resignKey()
        level = .normal
    }
}
