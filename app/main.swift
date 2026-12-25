// Key mapping for Liên Quân Mobile on an iPhone, over USB.
import AppKit

signal(SIGPIPE, SIG_IGN)  // a helper that died must not kill the app when the app writes to it
if CommandLine.arguments.contains("--selftest") { exit(selfTest() ? 0 : 1) }

MainActor.assumeIsolated {
    let controller = Controller()
    NSApplication.shared.delegate = controller
    NSApplication.shared.setActivationPolicy(.regular)
    NSApplication.shared.run()
}
