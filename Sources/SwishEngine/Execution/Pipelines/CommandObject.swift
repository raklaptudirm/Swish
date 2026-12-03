import Foundation
import Swiit
import SwishLibrary

// What a command and a pipeline are in Swift: the prelude's `Command` and
// `Pipeline` (Library+Shell.swift), built by hand or by the rewrite of the
// shell's constructs (Docs/Design/desugaring.md).
//
//     Command("ls", "-la", Glob("*.swift")).writing(1, to: "out").run()
//     Pipeline(from: xs, Command("sorted"), Command("prefix", "3")).output()
//
// Here is how they run: through the same machinery as a command typed at the
// prompt.

/// What a `Command` or a `Pipeline` value runs: its commands, the value fed in, and the stages
/// `#pipeline` found to be Swift, between the first `leading` commands and the rest.
struct PipelineParts {
    var commands: [Value]
    var input: Value? = nil
    /// The Swift stages, as one function of the lines of the commands before them.
    var stages: Value? = nil
    var leading = 0
    /// The redirects written on each Swift stage.
    var redirections: [[Value]] = []
    var variables: Value? = nil
    /// How it was written, when that was kept.
    var source: String? = nil
}

extension CommandRunner {
    /// The Swift bodies of `Command`'s and `Pipeline`'s methods that run them, by the names the
    /// prelude gives them.
    var commandMethods: [String: @Sendable ([String: Value]) throws -> Value] {
        let methods: [String: (PipelineParts) throws -> Value] = [
            // As a statement: its output goes where the shell's does.
            "run": { [unowned self] in statusValue(try runCommands($0, display: true)) },
            // In a chain or a condition: a function used as a command shows nothing.
            "runQuietly": { [unowned self] in statusValue(try runCommands($0, display: false)) },
            "check": { [unowned self] in try checkCommands($0) },
            "output": { [unowned self] in .output(try output($0)) },
            "start": { [unowned self] in
                Value(try startJob(try stages(of: $0), source: source(of: $0), capture: false))
            },
            "startCapturing": { [unowned self] in
                Value(try startJob(try stages(of: $0), source: source(of: $0), capture: true))
            },
        ]
        var bodies: [String: @Sendable ([String: Value]) throws -> Value] = [:]
        for (name, method) in methods {
            nonisolated(unsafe) let method = method
            // A command alone, or a pipeline's commands, what it is fed and its Swift stages.
            bodies["Command." + name] = { arguments in
                try method(PipelineParts(commands: [arguments["self"] ?? .nothing]))
            }
            bodies["Pipeline." + name] = { arguments in
                guard let pipeline = arguments["self"],
                    let commands = pipeline.field("commands")?.casting(to: [Value].self)
                else {
                    throw RuntimeError("not a Pipeline")
                }
                func present(_ value: Value?) -> Value? {
                    value.flatMap { $0.kind == .nothing ? nil : $0 }
                }
                return try method(
                    PipelineParts(
                        commands: commands,
                        input: present(pipeline.field("input")),
                        stages: present(pipeline.field("stages")),
                        leading: pipeline.field("leading")?.casting(to: Int.self) ?? 0,
                        redirections: (pipeline.field("redirections")?.casting(to: [Value].self)
                            ?? [])
                            .map { $0.casting(to: [Value].self) ?? [] },
                        variables: present(pipeline.field("variables")),
                        source: present(pipeline.field("source"))?.casting(to: String.self)
                    )
                )
            }
        }
        return bodies
    }

    /// `captureThrowing { … }`: as `capture(throwing: true)`.
    func captureThrowingBody(_ arguments: [String: Value]) throws -> Value {
        var arguments = arguments
        arguments["throwing"] = Value(true)
        return try captureBody(arguments)
    }

    /// `capture { … }`: the block, run with its output gathered.
    func captureBody(_ arguments: [String: Value]) throws -> Value {
        guard let body = arguments["body"], body.kind == .function else {
            throw RuntimeError("capture needs a block")
        }

        // What runs in it leaves the status it ends with.
        let before = lastStatus
        lastStatus = .success

        // Its statements run as statements, which say how they went.
        let text = try capturing {
            let result = try self.callBlock(body)
            // A block of one expression gives its value rather than running a statement, so says
            // its status here.
            if result.kind != .nothing { self.lastStatus = self.status(of: result) }
        }

        let status = lastStatus
        lastStatus = before
        let output = output(text, status: status)

        // Without `try`, failing is just what `.status` says.
        if arguments["throwing"]?.casting(to: Bool.self) == true && !status.succeeded {
            throw RuntimeError.commandFailure(
                "$(…) failed with status \(status.number)",
                output: output,
                runner: self
            )
        }

        return .output(output)
    }

    /// Runs a closure the language gave, as a block.
    func callBlock(_ closure: Value) throws -> Value {
        try interpreter.call(closure, with: [])
    }

    func runCommands(_ parts: PipelineParts, display: Bool) throws -> Status {
        try runPipeline(try stages(of: parts), source: source(of: parts), display: display)
    }

    /// As `try make`: failing throws a `CommandFailure`.
    func checkCommands(_ parts: PipelineParts) throws -> Value {
        let status = try runCommands(parts, display: true)
        if !status.succeeded {
            throw RuntimeError.commandFailure(
                "\(source(of: parts)) failed with status \(status.number)",
                output: Output(text: "", status: status),
                runner: self
            )
        }
        return statusValue(status)
    }

    /// As `$(…)`: its output is gathered, whatever its status.
    func output(_ parts: PipelineParts) throws -> Output {
        var status = Status.success
        let text = try capturing { status = try runCommands(parts, display: false) }
        return output(text, status: status)
    }

    /// The Output of a command's text and status, as `$(…)` gives it.
    func output(_ text: String, status: Status) -> Output {
        var text = text
        while text.last == "\n" { text.removeLast() }
        return Output(text: text, status: status)
    }

    /// The exit status a value gives: a Bool's truth, a `Status` or an
    /// `Output` how its command ended; anything else succeeded.
    func status(of value: Value) -> Status {
        if let truth = value.casting(to: Bool.self) { return truth ? .success : .exited(1) }
        if value.isInstance(of: .named(preludeTypes.status)) {
            if let signal = value.field("signal")?.casting(to: Int.self) {
                return .signaled(Int32(signal))
            }
            return .exited(Int32(value.field("code")?.casting(to: Int.self) ?? 0))
        }
        // `await build && echo ok`: an Output's status is its command's.
        return value.commandOutput?.status ?? .success
    }

    /// A command statement's value: how it ended.
    func statusValue(_ status: Status) -> Value {
        preludeTypes.make(
            preludeTypes.status,
            [
                "code": status.code.map { Value($0) } ?? Value.nothing,
                "signal": status.signal.map { Value($0) } ?? Value.nothing,
                "succeeded": Value(status.succeeded),
            ]
        )
    }

    func stages(of parts: PipelineParts) throws -> [Stage] {
        guard let swift = parts.stages else {
            return try stages(input: parts.input, commands: try parts.commands.map(spec))
        }
        // `#pipeline` decided what each stage is: the commands are programs.
        let programs = try parts.commands.map { command in
            try program(of: try spec(command))
        }
        var environment: [(String, String)] = []
        if let variables = parts.variables?.entries {
            environment = variables.map { ($0.key.description, $0.value.description) }
                .sorted { $0.0 < $1.0 }
        }
        // The run as a whole can read a file at its start, write one at its end, and send
        // standard error anywhere.
        var redirects: [ResolvedRedirect] = []
        for (index, written) in parts.redirections.enumerated() {
            for redirect in try written.map(redirect) {
                let allowed =
                    redirect.fd == 2 || (redirect.fd == 0 && index == 0)
                    || (redirect.fd != 0 && index == parts.redirections.count - 1)
                guard allowed else {
                    throw RuntimeError(
                        "only the first and last Swift stages of a pipeline can redirect their input and output"
                    )
                }
                redirects.append(redirect)
            }
        }
        let segment = Stage.segment(swift, redirects: redirects, environment: environment)
        return Array(programs[..<parts.leading]) + [segment] + programs[parts.leading...]
    }

    /// The commands as a person would type them, for messages and `jobs`.
    func source(of parts: PipelineParts) -> String {
        if let source = parts.source { return source }
        let input = parts.input
        let typed = parts.commands.map { command -> String in
            guard let words = command.field("words")?.casting(to: [Value].self) else {
                return command.description
            }
            return (command.field("isExternal")?.casting(to: Bool.self) == true ? "^" : "")
                + words.map { shellWord($0) }.joined(separator: " ")
        }
        return ((input.map { [$0.debugDescription] } ?? []) + typed).joined(separator: " | ")
    }

    /// A word as a shell would show it: quoted when it has spaces or quotes.
    private func shellWord(_ value: Value) -> String {
        if value.isInstance(of: .named(preludeTypes.glob)),
            let pattern = value.field("pattern")?.casting(to: String.self)
        {
            return Glob.unescape(pattern)
        }
        guard let text = value.casting(to: String.self) else { return value.description }
        guard !text.isEmpty, !text.contains(where: { " \t\n'\"\\$|&;<>(){}".contains($0) }) else {
            return "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        return text
    }

    /// A `Command` as it runs: its words expanded, its redirects resolved.
    func spec(_ command: Value) throws -> CommandSpec {
        guard command.kind == .structure,
            let words = command.field("words")?.casting(to: [Value].self)
        else {
            throw RuntimeError("\(command.typeName) isn't a Command")
        }

        var spec = CommandSpec(arguments: try words.flatMap(arguments))
        spec.external = command.field("isExternal")?.casting(to: Bool.self) == true

        if let redirections = command.field("redirections")?.casting(to: [Value].self) {
            spec.redirects = try redirections.map(redirect)
        }

        if let variables = command.field("variables")?.entries {
            spec.environment = variables.map { ($0.key.description, $0.value.description) }
                .sorted { $0.0 < $1.0 }
        }

        // `(by: "size")`: the tuple's elements, as arguments; a position is no label.
        if let call = command.field("arguments"), call.kind != .nothing {
            if call.kind == .tuple, let tuple = call.fields {
                spec.call = tuple.entries.map {
                    (label: Int($0.key) == nil ? $0.key : nil, value: $0.value)
                }
            } else {
                // `(x)` is x, not a tuple of one.
                spec.call = [(label: nil, value: call)]
            }
        }

        return spec
    }

    private func redirect(_ value: Value) throws -> ResolvedRedirect {
        let payload = value.enumPayload
        guard let name = value.enumCaseName, payload.count == 2,
            let fd = payload[0].value.casting(to: Int.self)
        else {
            throw RuntimeError("\(value.typeName) isn't a Redirection")
        }
        let target = payload[1].value
        // The cases are the prelude's `Redirection`'s.
        let modes: [String: RedirectMode] = [
            "reading": .read, "writing": .write, "appending": .append,
        ]
        guard let open = modes[name] else {
            guard name == "sending", let other = target.casting(to: Int.self) else {
                throw RuntimeError("no redirection '\(name)'")
            }
            return ResolvedRedirect(fd: Int32(fd), action: .duplicate(Int32(other)))
        }
        let paths = try arguments(target)
        guard paths.count == 1, case .text(let path) = paths[0] else {
            throw RuntimeError("ambiguous redirect: \(paths.count) files match")
        }
        return ResolvedRedirect(fd: Int32(fd), action: .open(path, open))
    }

    /// The arguments a word gives: a String is itself, a `Glob` the paths it
    /// matches, a `Spread` its items, a closure itself.
    func arguments(_ word: Value) throws -> [CommandArgument] {
        switch word.kind {
        case .string:
            return [.text(word.description)]
        case .function:
            return [.value(word)]
        case .structure where word.isInstance(of: .named(preludeTypes.glob)):
            guard let pattern = word.field("pattern")?.casting(to: String.self) else { return [] }
            return try expand(pattern).map(CommandArgument.text)
        case .structure where word.isInstance(of: .named(preludeTypes.spread)):
            guard let items = word.field("value")?.casting(to: [Value].self) else {
                return [.text(word.field("value")?.description ?? "")]
            }
            return items.map { .text($0.description) }
        default:
            return [.text(word.description)]
        }
    }
}

extension Value {
    /// The field of a struct value, by name.
    func field(_ name: String) -> Value? {
        entries?.first { $0.key == Value(name) }?.value
    }
}
