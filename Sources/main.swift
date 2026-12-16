import AppKit

if CommandLine.arguments.dropFirst().first == "kvm" {
    guard AppBuild.current.deviceSharing else { exit(7) }
    exit(KVMIPC.cli(Array(CommandLine.arguments.dropFirst(2))))
}

if AppBuild.current.deviceSharing { KeyArcCoreBridge.validateABI() }

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
