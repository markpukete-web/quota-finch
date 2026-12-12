import Foundation
import UsageBarCore
import UsageBarRuntime

switch Launch.decide(arguments: CommandLine.arguments, environment: ProcessInfo.processInfo.environment) {
case .renderPreview(let path):
    PreviewRenderer.run(path: path)
    exit(0)

case .renderProbe(let directory):
    MainActor.assumeIsolated {
        RenderProbe.run(directory: directory)
    }
    exit(0)

case .interactiveProbe:
    MainActor.assumeIsolated {
        RenderProbe.runInteractiveProbe()
    }
    exit(0)

case .statusItemProbe(let seconds, let states):
    MainActor.assumeIsolated {
        RenderProbe.runStatusItemProbe(seconds: seconds, states: states)
    }
    exit(0)

case .refuse(let message, let code):
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)

case .runApp:
    FileHandle.standardError.write(Data("usage-bar-renderer is a build-only helper and does not run the application\n".utf8))
    exit(1)
}
