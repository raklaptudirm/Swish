import Foundation
import Swiit
import SwishLibrary

/// A program that could not be started: what to report, and the status to end with.

struct SpawnFailure: Error {
    let message: String
    let status: Int32
}

/// What a pipeline's stage is, decided before anything runs.

enum Stage {
    case external(
        [String],
        skipBuiltins: Bool,
        redirects: [ResolvedRedirect],
        environment: [(String, String)]
    )
    /// A Swish function, which runs in the shell's own process; or a method of what flows in, as in
    /// `[p1, p2] | describe`.
    case function(
        Callee,
        [CommandArgument],
        redirects: [ResolvedRedirect],
        environment: [(String, String)]
    )
    /// A value feeding the pipeline, as in `[3, 1, 2] | sorted`.
    case value(Value)
    /// The stages `#pipeline` found to be Swift, as one function of the lines the programs before
    /// them write (`Pipeline.stages`).
    case segment(Value, redirects: [ResolvedRedirect], environment: [(String, String)])
    /// A name that may be a method of what flows in, decided when the first item arrives
    /// (Shell+Resolving.swift).
    case deferred(DeferredStage)

    var isExternal: Bool {
        if case .external = self { true } else { false }
    }

    var redirects: [ResolvedRedirect] {
        switch self {
        case .external(_, _, let redirects, _), .function(_, _, let redirects, _),
            .segment(_, let redirects, _):
            redirects
        case .deferred(let stage): stage.redirects
        case .value: []
        }
    }

    /// `NAME=value` given before the command.
    var environment: [(String, String)] {
        switch self {
        case .external(_, _, _, let environment), .function(_, _, _, let environment),
            .segment(_, _, let environment):
            environment
        case .deferred(let stage): stage.environment
        case .value: []
        }
    }
}

extension CommandRunner {
    /// Runs a pipeline. External stages are spawned first; then the
    /// in-process stages run on the shell's thread, streaming values
    /// between themselves and text to and from their external neighbours.
    ///
    /// `display` shows the result of a lone function call, as for any statement.
    func runPipeline(_ stages: [Stage], source: String, display: Bool) throws -> Status {
        // A stage that went on past an error in one of its items (`ls` of a path it can't read)
        // makes the pipeline a failure.
        let itemErrors = task.itemErrors
        let status = try runStages(stages, source: source, display: display)
        return task.itemErrors > itemErrors && status.succeeded ? .exited(1) : status
    }

    private func runStages(_ stages: [Stage], source: String, display: Bool) throws -> Status {
        if stages.count == 1 {
            switch stages[0] {
            // A function reading a file (`double < numbers`) streams it, below.
            case .function(let callee, let args, let redirects, let environment)
            where callee.receiver == nil && !redirects.contains(where: { $0.fd == 0 }):
                return try withEnvironment(environment) {
                    try withRedirects(redirects, recovering: { .exited($0.status) }) { _, _ in
                        try callCommand(callee, args, display: display)
                    }
                }
            // Swift stages alone are run as a function called alone is: their result is shown if
            // asked, and is the status.
            case .segment(let stages, let redirects, let environment)
            where !redirects.contains(where: { $0.fd == 0 }):
                return try withEnvironment(environment) {
                    try withRedirects(redirects, recovering: { .exited($0.status) }) { _, _ in
                        let input = preludeTypes.stream(readsProgram: false) { nil }
                        let result = try interpreter.call(stages, with: [input])
                        if display { try displayItems(result) }
                        return self.status(of: result)
                    }
                }
            case .external(let argv, let skipBuiltins, let redirects, let environment)
            where !skipBuiltins && services.hasBuiltin(named: argv[0]):
                return try withEnvironment(environment) {
                    try withRedirects(redirects) { _, _ in .exited(services.runBuiltin(argv)!) }
                }
            default:
                break
            }
        }

        // Only one thread runs Swish code, so a pipeline can have one run of
        // in-process stages; two runs would each wait on the other.
        let inProcess = stages.indices.filter { !stages[$0].isExternal }
        if let first = inProcess.first, let last = inProcess.last,
            last - first + 1 != inProcess.count
        {
            throw RuntimeError("a pipeline can only have one run of Swish functions for now")
        }
        let segment = inProcess.first.map { $0...inProcess.last! }
        // The run as a whole can read a file at its start, write one at its
        // end, and send standard error anywhere.
        var segmentRedirects: [ResolvedRedirect] = []
        if let segment {
            for index in segment {
                for redirect in stages[index].redirects {
                    let allowed =
                        redirect.fd == 2
                        || (redirect.fd == 0 && index == segment.lowerBound)
                        || (redirect.fd != 0 && index == segment.upperBound)
                    guard allowed else {
                        throw RuntimeError(
                            "only the first and last Swish functions in a pipeline can redirect their input and output"
                        )
                    }
                    segmentRedirects.append(redirect)
                }
            }
        }

        let job = Job(source: source, runner: self)
        var input: Int32 = -1
        var segmentInput: Int32 = -1
        var segmentOutput: Int32 = -1
        for (index, stage) in stages.enumerated() {
            let isLast = index == stages.count - 1
            var next: (read: Int32, write: Int32)?
            if !isLast, segment?.contains(index) != true || index == segment?.upperBound {
                guard let pipe = makePipe() else {
                    if input >= 0 { close(input) }
                    if segmentInput >= 0 { close(segmentInput) }
                    if segmentOutput >= 0 { close(segmentOutput) }
                    _ = waitForeground(job)
                    throw RuntimeError("pipe: \(errorMessage(errno))")
                }
                next = pipe
            }
            defer { input = next?.read ?? -1 }

            guard case .external(let argv, _, let redirects, let environment) = stage else {
                // In-process: remember where the run reads from and writes to.
                if index == segment?.lowerBound { segmentInput = input }
                if index == segment?.upperBound, let next { segmentOutput = next.write }
                continue
            }

            let result = launch(
                argv,
                redirects: redirects,
                environment: environment,
                input: input,
                output: next?.write ?? stdoutFD,
                pgid: jobControl.isInteractive ? job.pgid : -1,
                foreground: ownsTerminal
            )
            if input >= 0 { close(input) }
            if let next { close(next.write) }

            switch result {
            case .success(let pid):
                if jobControl.isInteractive && job.pgid == 0 { job.pgid = pid }
                job.running.append(pid)
                if isLast { job.lastPid = pid }
            case .failure(let failure):
                services.report(failure.message)
                if isLast { job.status = .exited(failure.status) }
            }
        }
        if input >= 0 { close(input) }

        var failure: (any Error)?
        // How a stage ended that raised an error `2>` caught.
        var caught: Status?
        if let segment {
            do {
                let pipeOutput = segmentOutput >= 0 ? segmentOutput : stdoutFD
                try withEnvironment(stages[segment].flatMap(\.environment)) {
                    try withRedirects(
                        segmentRedirects,
                        input: segmentInput,
                        output: pipeOutput,
                        recovering: { caught = .exited($0.status) }
                    ) { input, output in
                        // Text for the next program, or, if it went to a file or
                        // the terminal, formatted as it would be displayed.
                        try runSegment(
                            stages[segment],
                            input: input,
                            output: output,
                            toExternal: segmentOutput >= 0 && output == segmentOutput
                        )
                    }
                }
            } catch {
                failure = error
            }
            // Closing lets the stages on either side see EOF or SIGPIPE.
            if segmentInput >= 0 { close(segmentInput) }
            if segmentOutput >= 0 { close(segmentOutput) }
        }

        var status = Status.success
        if !job.running.isEmpty || stages.last?.isExternal == true {
            let externalStatus = job.running.isEmpty ? job.status : waitForeground(job)
            if stages.last?.isExternal == true { status = externalStatus }
        }
        if let failure { throw failure }
        if let caught, stages.last?.isExternal != true { status = caught }
        return status
    }

    /// Starts one program of a pipeline with its descriptors and redirects.
    /// A redirect that can't be opened fails the stage like a missing
    /// command: the rest of the pipeline still runs.
    func launch(
        _ argv: [String],
        redirects: [ResolvedRedirect],
        environment: [(String, String)],
        input: Int32,
        output: Int32,
        pgid: pid_t,
        foreground: Bool
    ) -> Result<pid_t, SpawnFailure> {
        var descriptors = DescriptorTable([0: input >= 0 ? input : 0, 1: output, 2: stderrFD])
        do {
            try descriptors.apply(redirects)
            defer { descriptors.closeFiles() }
            // Children inherit the environment as it is when they start.
            return withEnvironment(environment) {
                spawn(argv, pgid: pgid, descriptors: descriptors, foreground: foreground)
            }
        } catch {
            return .failure(SpawnFailure(message: "\(error)", status: 1))
        }
    }

    /// Gives `job` the terminal and waits until it finishes or stops. A job
    /// stopped with ^Z keeps its terminal modes and goes to `jobs`.
    func waitForeground(_ job: Job) -> Status {
        // A task in the background waits for its programs without the terminal.
        let ownsTerminal = ownsTerminal
        if ownsTerminal && job.pgid > 0 {
            jobControl.give(terminalTo: job.pgid)
        }
        defer {
            if ownsTerminal { jobControl.takeTerminalBack() }
        }

        while let pid = job.running.first {
            var raw: Int32 = 0
            // Cancelling the task stops its programs, which ends the wait.
            let waited = Interpreter.whileWaiting(wake: { job.send(SIGTERM) }) {
                waitpid(pid, &raw, WUNTRACED)
            }
            guard waited == pid else {
                if errno == EINTR { continue }
                job.running.removeFirst()
                continue
            }
            if WaitStatus(raw).stopped {
                if ownsTerminal { job.modes = jobControl.currentModes() }
                job.state = .stopped
                job.reported = true
                jobControl.adopt(job)
                writeAll(
                    STDERR_FILENO,
                    "\n" + job.line(styled: DisplayStyle.enabled(for: STDERR_FILENO)) + "\n"
                )
                return .exited(128 + SIGTSTP)
            }
            job.running.removeFirst()
            if pid == job.lastPid {
                job.status = decode(raw, quiet: job.cancelled)
            }
        }
        return job.status
    }

    /// A job's status from `waitpid`'s, reporting the signal that ended it,
    /// unless `quiet` (a job you cancelled ended as you asked).
    private func decode(_ raw: Int32, quiet: Bool = false) -> Status {
        let status = Status(WaitStatus(raw))
        if case .signaled(let signal) = status {
            switch signal {
            case SIGINT: if jobControl.isInteractive { writeAll(STDERR_FILENO, "\n") }
            case SIGPIPE: break
            default: if !quiet { services.report(String(cString: strsignal(signal))) }
            }
        }
        return status
    }

    private func spawn(
        _ argv: [String],
        pgid: pid_t,
        descriptors: DescriptorTable,
        foreground: Bool
    ) -> Result<pid_t, SpawnFailure> {
        let name = argv[0]
        guard let path = findExecutable(name) else {
            return .failure(
                SpawnFailure(
                    message: "\(name): command not found" + services.commandNotFoundHint(name),
                    status: 127
                )
            )
        }

        // Each changed descriptor, as (the child's, ours). One of ours that
        // is also a target, as in `>&2 2> file`, is copied out of the way
        // first, so the order the child applies them in can't matter.
        let changed = descriptors.map.filter { $0.key != $0.value }
        var mapped: [(target: Int32, source: Int32)] = []
        var copies: [Int32] = []
        for (target, source) in changed {
            var source = source
            if changed.keys.contains(source) {
                source = fcntl(source, F_DUPFD_CLOEXEC, 10)
                copies.append(source)
            }
            mapped.append((target, source))
        }
        defer { copies.forEach { close($0) } }

        let code: Int32
        switch spawnProcess(
            path,
            argv,
            pgid: pgid,
            descriptors: mapped,
            terminal: jobControl.isInteractive && foreground ? jobControl.terminal : nil
        ) {
        case .success(let pid): return .success(pid)
        case .failure(let error): code = error.code
        }
        let status: Int32 = code == ENOENT ? 127 : 126
        return .failure(
            SpawnFailure(message: "\(name): \(errorMessage(code).lowercased())", status: status)
        )
    }

    /// Finds `name` on PATH; names containing a slash are used as-is.
    func findExecutable(_ name: String) -> String? {
        if name.contains("/") { return name }
        let searchPath = env("PATH") ?? "/usr/bin:/bin"
        for directory in searchPath.split(separator: ":", omittingEmptySubsequences: false) {
            let candidate = (directory.isEmpty ? "." : String(directory)) + "/" + name
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: candidate, isDirectory: &isDirectory),
                !isDirectory.boolValue,
                access(candidate, X_OK) == 0
            {
                return candidate
            }
        }
        return nil
    }
}

/// A pipe whose ends are closed on exec, so children inherit only what's
/// dup'd onto their stdin/stdout, never a stray end that would keep a
/// reader from seeing EOF.
func makePipe() -> (read: Int32, write: Int32)? {
    var fds: [Int32] = [-1, -1]
    guard pipe(&fds) == 0 else { return nil }
    for fd in fds { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
    return (fds[0], fds[1])
}
