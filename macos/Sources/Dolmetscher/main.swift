import AppKit
import Foundation
import DolmetscherCore

let arguments = CommandLine.arguments

if let index = arguments.firstIndex(of: "--self-test") {
    let reportPath: String?
    if index + 1 < arguments.count && !arguments[index + 1].hasPrefix("--") {
        reportPath = arguments[index + 1]
    } else {
        reportPath = nil
    }
    exit(runSelfTest(reportPath: reportPath))
}

if let index = arguments.firstIndex(of: "--import-key-from-file"), index + 1 < arguments.count {
    let target = index + 2 < arguments.count && !arguments[index + 2].hasPrefix("--")
        ? arguments[index + 2]
        : CredentialTarget.elevenLabs.rawValue
    exit(runImportKey(path: arguments[index + 1], targetArgument: target))
}

var smokeReportPath: String?
if let index = arguments.firstIndex(of: "--smoke-check"),
   index + 1 < arguments.count,
   !arguments[index + 1].hasPrefix("--") {
    smokeReportPath = arguments[index + 1]
}

let application = NSApplication.shared
let delegate = AppDelegate(smokeReportPath: smokeReportPath)
application.delegate = delegate
application.setActivationPolicy(.regular)
withExtendedLifetime(delegate) {
    application.run()
}
