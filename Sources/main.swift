import AppKit

if CommandLine.arguments.dropFirst().first == "kvm" {
    exit(KVMIPC.cli(Array(CommandLine.arguments.dropFirst(2))))
}

KeyArcCoreBridge.validateABI()

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
