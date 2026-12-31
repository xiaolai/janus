import AppKit
import Darwin
import Foundation
import SwiftUI

private struct FixtureOptions {
    var title: String = "Janus Test Target"
    var titleFile: String?
    var allowDuplicate: Bool = false
    var hangAfterMs: Int?

    static func parse(arguments: [String]) -> FixtureOptions {
        var opts = FixtureOptions()
        var i = 1
        while i < arguments.count {
            switch arguments[i] {
            case "--title":
                if i + 1 < arguments.count {
                    opts.title = arguments[i + 1]
                    i += 1
                }
            case "--title-file":
                if i + 1 < arguments.count {
                    opts.titleFile = arguments[i + 1]
                    i += 1
                }
            case "--allow-duplicate":
                opts.allowDuplicate = true
            case "--hang-after-ms":
                if i + 1 < arguments.count, let ms = Int(arguments[i + 1]), ms >= 0 {
                    opts.hangAfterMs = ms
                    i += 1
                }
            default:
                break
            }
            i += 1
        }
        return opts
    }
}

@MainActor
private final class TargetState: ObservableObject {
    @Published var windowTitle: String
    @Published var toggleValue: Bool = false

    private let titleFile: String?
    private var pollTimer: DispatchSourceTimer?

    init(options: FixtureOptions) {
        self.windowTitle = options.title
        self.titleFile = options.titleFile

        if let titleFile = options.titleFile {
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
            timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100))
            timer.setEventHandler { [weak self] in
                guard let content = try? String(contentsOfFile: titleFile, encoding: .utf8) else { return }
                let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                MainActor.assumeIsolated {
                    if self?.windowTitle != trimmed {
                        self?.windowTitle = trimmed
                    }
                }
            }
            timer.resume()
            self.pollTimer = timer
        }

        if let hangMs = options.hangAfterMs {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(hangMs)) {
                // Intentionally block main thread for real-machine AX hang testing.
                let sem = DispatchSemaphore(value: 0)
                sem.wait()
            }
        }
    }
}

@main
struct JanusTestTargetApp: App {
    @StateObject private var state: TargetState

    init() {
        let options = FixtureOptions.parse(arguments: CommandLine.arguments)
        if !options.allowDuplicate {
            let targetBundleID = Bundle.main.bundleIdentifier ?? "com.lixiaolai.janus.test-target"
            let myPID = getpid()
            let duplicates = NSRunningApplication.runningApplications(withBundleIdentifier: targetBundleID)
                .filter { !$0.isTerminated && $0.processIdentifier > 0 && $0.processIdentifier != myPID }
            if !duplicates.isEmpty {
                let pids = duplicates.map { String($0.processIdentifier) }.joined(separator: ", ")
                fputs("Refusing to launch duplicate instance of \(targetBundleID) (running pid: \(pids)); pass --allow-duplicate to override.\n", stderr)
                Darwin.exit(1)
            }
        }
        _state = StateObject(wrappedValue: TargetState(options: options))
    }

    var body: some Scene {
        WindowGroup(state.windowTitle) {
            VStack(alignment: .leading, spacing: 12) {
                Text(state.windowTitle)
                    .font(.headline)
                    .accessibilityIdentifier("target.title.label")
                Toggle("Sample Fixture Toggle", isOn: $state.toggleValue)
                    .accessibilityIdentifier("target.sample.toggle")
            }
            .padding(24)
            .frame(minWidth: 320, minHeight: 160)
        }
    }
}
