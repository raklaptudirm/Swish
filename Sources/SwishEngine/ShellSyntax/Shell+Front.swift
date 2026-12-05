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

extension Names.Member {
    /// A method or property of a type as its extensions name it; nil for an initializer.
    init?(_ symbol: Symbol) {
        switch symbol {
        case .method(let method):
            self.init(name: method.name, role: .function, staticOnly: method.isStatic)
        case .property(let property):
            self.init(
                name: property.name,
                role: property.isStatic ? .staticMember : .member,
                staticOnly: property.isStatic
            )
        case .enumCase(let enumCase):
            self.init(name: enumCase.name, role: .staticMember, staticOnly: true)
        default:
            return nil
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

        var names = Names(roles: roles)
        var membersOfType: [String: [Names.Member]] = [:]
        names.typeMembers = { [unowned self] name in
            if let known = membersOfType[name] { return known }
            var members: [String: Names.Member] = [:]
            let type = TypeRef(named: name, in: interpreter)
            let symbols = type.map { TypeExpression.named($0).members(in: interpreter) } ?? []
            for member in symbols.compactMap(Names.Member.init) {
                // A bare name is the property where the type has a method of the name too
                // (`count`, and `count(where:)`).
                if members[member.name]?.role == .function || members[member.name] == nil {
                    members[member.name] = member
                }
            }
            let found = Array(members.values)
            membersOfType[name] = found
            return found
        }

        let front = Front(bound: names)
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
