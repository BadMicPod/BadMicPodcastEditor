import Foundation

/// Headless feature checks: `BadMic Podcast Editor --test-imports <dir>` and `--test-multicam <dir>`.
@MainActor
enum FeatureTests {
    nonisolated static func runIfRequested() {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--test-imports"), args.count > i + 1 {
            let dir = URL(fileURLWithPath: args[i + 1])
            Task { @MainActor in
                await runImports(dir)
                exit(0)
            }
            return
        }
        if let i = args.firstIndex(of: "--test-multicam"), args.count > i + 1 {
            let dir = URL(fileURLWithPath: args[i + 1])
            Task { @MainActor in
                await runMulticam(dir)
                exit(0)
            }
            return
        }
    }

    static func runImports(_ dir: URL) async {
        // Stubs: filled in by Prompts 1 and 2.
        print("PASS imports (stub)")
    }

    static func runMulticam(_ dir: URL) async {
        // Stubs: filled in by Prompts 3, 5 and 6.
        print("PASS multicam (stub)")
    }
}
