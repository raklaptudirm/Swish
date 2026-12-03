import Foundation
import Swiit

/// A command as it runs: its words expanded, its redirects resolved.
struct CommandSpec {
    /// The name, then its arguments.
    var arguments: [CommandArgument]
    var external = false
    var redirects: [ResolvedRedirect] = []
    var environment: [(String, String)] = []
}

extension CommandRunner {
    /// The stages of commands fed `input`, if any: each a program, as `#pipeline` decided (a
    /// `Command` written by hand is one too).
    func stages(input: Value?, commands: [CommandSpec]) throws -> [Stage] {
        (input.map { [Stage.value($0)] } ?? []) + (try commands.map(program(of:)))
    }

    /// A command `#pipeline` found to be a program: a builtin or one on the path.
    func program(of command: CommandSpec) throws -> Stage {
        guard case .text(let name)? = command.arguments.first else {
            throw RuntimeError("a closure can't be a command name")
        }
        return try program(
            command.arguments,
            name,
            command,
            command.redirects,
            command.environment
        )
    }

    /// A builtin or a program on the path.
    private func program(
        _ arguments: [CommandArgument],
        _ name: String,
        _ command: CommandSpec,
        _ redirects: [ResolvedRedirect],
        _ environment: [(String, String)]
    ) throws -> Stage {
        let argv = try arguments.map { argument -> String in
            guard case .text(let text) = argument else {
                throw RuntimeError(
                    "\(name) isn't a method or a function, and a program can't take a closure or (…)"
                )
            }
            return text
        }

        // A builtin that becomes a program, as `run` becomes Swish on a task file.
        if !command.external,
            let program = try services.program(ofBuiltin: name, arguments: Array(argv.dropFirst()))
        {
            return .external(
                program,
                skipBuiltins: true,
                redirects: redirects,
                environment: environment
            )
        }

        return .external(
            argv,
            skipBuiltins: command.external,
            redirects: redirects,
            environment: environment
        )
    }
}
