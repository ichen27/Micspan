import AppKit

do {
    if let code = try Diagnostics.run(Array(CommandLine.arguments.dropFirst())) { exit(code) }
} catch {
    fputs("\(error.localizedDescription)\n", stderr)
    exit(2)
}

let application = NSApplication.shared
application.setActivationPolicy(.accessory)
if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--render-demo" {
    try renderPreview(at: CommandLine.arguments[2])
    exit(0)
}
let delegate = Application()
application.delegate = delegate
application.run()
