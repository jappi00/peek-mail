import AppKit
import Foundation

// `peekmail`: Peek Mail's command-line tool. Ships inside the app (Contents/Helpers) and is linked into
// /usr/local/bin by Peek Mail → Install Command Line Tool…
//
// PDF output renders with WebKit, which needs a running AppKit event loop; everything else runs without one,
// so the other commands also work over SSH.

let arguments = Array(CommandLine.arguments.dropFirst())
let needsAppKit = CLI.needsAppKit(arguments)

Task { @MainActor in
    let status = await CLI.main(arguments)
    exit(status)
}

if needsAppKit {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    app.run()
} else {
    dispatchMain()
}
