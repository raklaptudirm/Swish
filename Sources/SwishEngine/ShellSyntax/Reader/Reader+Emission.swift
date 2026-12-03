import Foundation

// What the reader gives back: the Swift each form means.

extension Reader {
    static func string(literal: String) -> String {
        var out = "\""
        for c in literal {
            switch c {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\t": out += "\\t"
            case "\r": out += "\\r"
            case "\0": out += "\\0"
            default: out.append(c)
            }
        }
        return out + "\""
    }

    func emit(_ chain: Chain, statement: Bool) -> String {
        let display = !chain.isCondition && chain.links.isEmpty && statement
        func status(_ operand: Operand) -> String {
            switch operand {
            case .command(let pipeline):
                if let kind = pipeline.throwing {
                    return "\(kind.keyword) \(emit(pipeline)).check()"
                }
                return "\(emit(pipeline)).\(display ? "run" : "runQuietly")()"
            case .expression(let text):
                let value = operand.isOptionalAttempt ? "(\(text)) != nil" : text
                return "exitStatus(of: \(value))"
            }
        }

        // `exit 1` alone leaves the program, which a `guard` knows when it is a call that never
        // returns.
        if chain.links.isEmpty, !chain.isCondition, case .command(let pipeline) = chain.first,
            pipeline.throwing == nil,
            pipeline.input == nil,
            pipeline.commands.count == 1,
            case .text(let pieces)? = pipeline.commands[0].words.first,
            pieces == [.literal("exit")]
        {
            return "exitShell(\(emit(pipeline.commands[0])))"
        }

        var result = status(chain.first)
        for link in chain.links {
            result += ".\(link.isAnd ? "and" : "or") { \(status(link.operand)) }"
        }

        return chain.isCondition ? "(\(result)).succeeded" : result
    }

    /// A pipeline as `#pipeline`, which decides what each stage is from the type flowing into it:
    /// `from:` the value fed in, then each command as its name (`stage:`, or `program:` for
    /// `^name`) followed by its words, call arguments, variables and redirects.
    func emit(_ pipeline: Pipeline) -> String {
        var arguments = pipeline.input.map { ["from: \($0)"] } ?? []
        for command in pipeline.commands {
            arguments += stage(command)
        }
        arguments.append("source: \(Reader.string(literal: pipeline.source))")
        return "#pipeline(\(arguments.joined(separator: ", ")))"
    }

    /// A command as the arguments of `#pipeline` that are its stage.
    func stage(_ command: Command) -> [String] {
        var arguments: [String] = []
        for (index, word) in command.words.enumerated() {
            switch word {
            case .closure(let source):
                arguments.append(source)
            case .text(let pieces) where index == 0:
                // A name that is not written out is known only when it runs: a program's.
                let label = command.external ? "program" : "stage"
                arguments.append("\(label): \(emit(word: pieces))")
            case .text(let pieces):
                if pieces.count == 1, case .spread(let value) = pieces[0] {
                    arguments.append("spread: \(value)")
                } else if let pattern = pattern(pieces) {
                    arguments.append("glob: \(pattern)")
                } else {
                    arguments.append(emit(text: pieces))
                }
            }
        }

        for argument in command.call ?? [] {
            arguments.append("call\(argument.label.map { "_\($0)" } ?? ""): \(argument.value)")
        }
        if !command.environment.isEmpty {
            arguments.append("environment: \(environment(command))")
        }
        for redirect in command.redirects {
            // Standard input from a file is what the stage reads: its lines.
            let reads =
                if case .file(_, .read) = redirect.target { redirect.fd == 0 } else { false }
            arguments.append((reads ? "input" : "redirect") + ": Redirection.\(emit(redirect))")
        }
        return arguments
    }

    func emit(_ command: Command) -> String {
        var out =
            "Command("
            + command.words
            .map { word in
                switch word {
                case .text(let pieces): emit(word: pieces)
                case .closure(let source): source
                }
            }
            .joined(separator: ", ") + ")"

        if command.external { out += ".external()" }

        if !command.environment.isEmpty { out += ".environment(\(environment(command)))" }
        for redirect in command.redirects { out += ".\(emit(redirect))" }
        return out
    }

    /// `X=1 cmd`'s variables, as a dictionary.
    func environment(_ command: Command) -> String {
        let pairs = command.environment.map {
            "\(Reader.string(literal: $0.name)): \(emit(text: $0.value))"
        }
        return "[\(pairs.joined(separator: ", "))]"
    }

    /// A redirect, as the call of `Command`'s method that adds it, or of the `Redirection` case.
    func emit(_ redirect: Redirect) -> String {
        switch redirect.target {
        case .file(let pieces, .read): "reading(\(redirect.fd), from: \(emit(word: pieces)))"
        case .file(let pieces, .write): "writing(\(redirect.fd), to: \(emit(word: pieces)))"
        case .file(let pieces, .append): "appending(\(redirect.fd), to: \(emit(word: pieces)))"
        case .descriptor(let other): "sending(\(redirect.fd), to: \(other))"
        }
    }

    func emit(word pieces: [Piece]) -> String {
        if pieces.count == 1, case .spread(let value) = pieces[0] { return "Spread(\(value))" }
        return pattern(pieces).map { "Glob(\($0))" } ?? emit(text: pieces)
    }

    /// A word with a wildcard in it, as the pattern's text: the rest of it escaped. Nil for a word
    /// without one.
    func pattern(_ pieces: [Piece]) -> String? {
        guard pieces.contains(where: { if case .glob = $0 { true } else { false } }) else {
            return nil
        }
        let pattern = pieces.map { piece -> Piece in
            switch piece {
            case .literal(let text): .literal(Glob.escape(text))
            case .glob(let text): .literal(text.replacingOccurrences(of: "?", with: "\\?"))
            case .expression(let value), .spread(let value):
                .expression("escapingWildcards(\"\\(\(value))\")")
            }
        }
        return emit(text: pattern)
    }

    func emit(text pieces: [Piece]) -> String {
        var merged: [Piece] = []
        for piece in pieces {
            switch piece {
            case .literal(let t), .glob(let t):
                if case .literal(let before)? = merged.last {
                    merged[merged.count - 1] = .literal(before + t)
                } else {
                    merged.append(.literal(t))
                }
            case .expression(let v), .spread(let v): merged.append(.expression(v))
            }
        }
        if merged.isEmpty { return "\"\"" }
        var out = "\""
        for piece in merged {
            switch piece {
            case .literal(let t): out += String(Reader.string(literal: t).dropFirst().dropLast())
            case .expression(let v), .spread(let v): out += "\\(shellText(\(v)))"
            case .glob: break
            }
        }
        return out + "\""
    }
}
