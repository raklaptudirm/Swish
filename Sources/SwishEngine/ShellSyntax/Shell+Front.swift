import Foundation
import Swiit

extension Names.Role {
    init(_ symbol: Symbol) {
        switch symbol {
        case .variable, .property, .enumCase: self = .variable
        case .function, .method, .initializer: self = .function
        case .type, .genericParameter, .associatedType: self = .type
        }
    }
}

extension Shell {
    /// The shell's front end for this shell's names.
    func makeFront(recovering: Bool = false) -> Front {
        let roles = Dictionary(
            interpreter.globals().map { ($0.name, Names.Role($0)) },
            uniquingKeysWith: { first, _ in first }
        )

        let front = Front(bound: Names(roles: roles))
        front.closureArity = { [unowned self] (name: String) -> Int? in
            for overload in runner.commandFunctions(named: name)?.overloads ?? [] {
                for parameter in overload.callable?.signature.parameters ?? [] {
                    if case .function(let function) = parameter.type {
                        return function.parameters.count
                    }
                }
            }
            return nil
        }

        front.isMethodWithoutInput = { [unowned self] name in
            runner.isStageMethod(name) && runner.commandFunctions(named: name) == nil
                && builtins[name] == nil
                && runner.findExecutable(name) == nil
        }

        front.recovering = recovering

        front.swiftHighlight = { [unowned self] source in
            self.interpreter.highlighting(source)
                .map { span in
                    let kind: HighlightKind =
                        switch span.kind {
                        case .keyword: .keyword
                        case .function: .command
                        case .string: .string
                        case .number: .number
                        case .constant: .constant
                        case .variable: .variable
                        case .comment: .comment
                        case .type: .type
                        case .punctuation: .punctuation
                        }
                    return HighlightSpan(range: span.range, kind: kind)
                }
        }

        return front
    }

    /// How to color the source, in characters, which may be half typed.
    func highlightSpans(_ source: String) -> [HighlightSpan] {
        (try? makeFront(recovering: true).cureWithSpans(source).spans) ?? []
    }

    /// The source as Swift, its shell forms read.
    func cured(_ source: String) throws -> String {
        let front = makeFront()
        let cured = try front.cure(source)
        let (result, marks) = removingMarks(from: cured)
        programKnowledge.scriptMarks.merge(marks) { $1 }
        if ProcessInfo.processInfo.environment["SWISH_SHOWCURE"] != nil {
            FileHandle.standardError.write(Data((result + "\n").utf8))
        }
        return result
    }
}
