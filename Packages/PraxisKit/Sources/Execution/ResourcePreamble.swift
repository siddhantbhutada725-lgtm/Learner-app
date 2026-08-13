import Foundation

/// Applies `setrlimit` **inside the child**, before any generated code runs.
///
/// `Foundation.Process` offers no hook between fork and exec, and calling `setrlimit` in the
/// parent would limit *Praxis itself* — a 5-second CPU cap on the app, which is not a
/// sandbox but a crash. Raw `fork()` in a multithreaded Swift process is worse, and a shell
/// is permanently off the allowlist. So the limits are applied by the child to itself, in a
/// wrapper that runs first and then hands over.
///
/// This holds against hostile code because **the hard limit is lowered, and a hard limit can
/// never be raised again** by an unprivileged process. Code running afterwards cannot undo
/// it, only lower it further.
///
/// The wrapper is a separate file from the user's source so that line numbers in tracebacks
/// still refer to the code the learner wrote.
enum ResourcePreamble {

    /// The wrapper source, or `nil` for runtimes with no in-process limits API.
    ///
    /// Swift is the honest `nil` here: a compiled-and-run script has no equivalent of
    /// `resource.setrlimit` available before `main`, so it is confined by the sandbox
    /// profile and the wall-clock kill alone. `CodeRunner.Result` reports which layers
    /// applied rather than implying all of them did.
    static func wrapper(for runtime: Runtime, limits: CodeRunner.Limits,
                        sourceFile: String) -> String? {
        switch runtime {
        case .python3:
            """
            import resource, runpy, sys
            # Hard limits: lowered here, and unraisable afterwards by anything this process
            # goes on to run.
            resource.setrlimit(resource.RLIMIT_CPU, (\(limits.cpuSeconds), \(limits.cpuSeconds)))
            resource.setrlimit(resource.RLIMIT_FSIZE, (\(limits.fileSizeBytes), \(limits.fileSizeBytes)))
            resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
            resource.setrlimit(resource.RLIMIT_NPROC, (0, 0))
            try:
                resource.setrlimit(resource.RLIMIT_AS, (\(limits.addressSpaceBytes), \(limits.addressSpaceBytes)))
            except (ValueError, OSError):
                # Some builds refuse an address-space cap. The other limits, the sandbox,
                # and the wall clock still apply.
                pass
            sys.argv = [\(quoted(sourceFile))]
            runpy.run_path(\(quoted(sourceFile)), run_name="__main__")
            """

        case .node:
            """
            // Node exposes no setrlimit binding. The heap ceiling arrives via NODE_OPTIONS
            // (--max-old-space-size), and CPU is bounded by the wall-clock kill.
            process.argv = [process.argv[0], \(quoted(sourceFile))];
            require(\(quoted(sourceFile)));
            """

        case .swift:
            nil
        }
    }

    /// Which defences actually applied, so the caller can report the truth rather than the
    /// intent.
    static func appliedLayers(for runtime: Runtime) -> Set<CodeRunner.Layer> {
        switch runtime {
        case .python3: [.separateProcess, .sandboxProfile, .resourceLimits, .wallClock]
        case .node:    [.separateProcess, .sandboxProfile, .heapCeiling, .wallClock]
        case .swift:   [.separateProcess, .sandboxProfile, .wallClock]
        }
    }

    /// A JavaScript/Python string literal for a path. The path is app-generated, but a value
    /// interpolated into source is a value that can rewrite the source.
    private static func quoted(_ path: String) -> String {
        let escaped = path
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}
