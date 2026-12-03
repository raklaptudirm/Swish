import Foundation
import Swiit

// `#pipeline(…)`: what each stage of a pipeline is, decided as the program is checked, from the
// type of what flows into it (Docs/Design/typed-stages.md). The expansion is a `Pipeline` whose
// stages that are Swift are one closure the checker types, so a stage's closure knows its
// parameter's type.
//
// The front end writes a pipeline's stages as the macro's arguments: `from:` the value fed in,
// then each stage as `stage: "name"` (or `program: "name"` for `^name`) followed by its words
// (unlabeled; `spread:` for `$x` alone and `glob:` for a pattern), `call:` or `call_label:` for each
// argument written in parentheses, `environment:` and `redirect:`; and `source:` the pipeline as it
// was written.

extension Shell {
    /// The macro the front end writes a pipeline as.
    var pipelineMacro: ExpressionMacro {
        ExpressionMacro("pipeline") { [unowned self] expansion in
            var expander = try PipelineExpander(shell: self, expansion: expansion)
            let expanded = try expander.expand()
            if ProcessInfo.processInfo.environment["SWISH_SHOWCURE"] != nil {
                FileHandle.standardError.write(Data(("#pipeline: " + expanded + "\n").utf8))
            }
            return expanded
        }
    }
}

/// One expansion of `#pipeline`: the stages as written, and what each was found to be so far.
struct PipelineExpander {
    typealias Argument = ExpressionMacro.Expansion.Argument

    /// A stage as the front end wrote it.
    struct WrittenStage {
        var name: String
        /// `^name`: a program, whatever else has the name.
        var isProgram: Bool
        var words: [Word] = []
        /// The arguments written in parentheses, by label and placeholder.
        var call: [(label: String?, placeholder: String)]?
        var environment: [String] = []
        var redirects: [String] = []
    }

    /// A word of a stage, by its placeholder.
    enum Word {
        /// Written out: its text is known now.
        case text(String, String)
        case closure(String)
        /// Text with a value in it, known when it runs.
        case interpolated(String)
        /// `$x` alone: the value, or its items.
        case spread(String)
        /// A pattern, whose paths are found when it runs.
        case glob(String)

        var placeholder: String {
            switch self {
            case .text(_, let placeholder), .closure(let placeholder),
                .interpolated(let placeholder), .spread(let placeholder), .glob(let placeholder):
                placeholder
            }
        }

        /// How binding a command line sees it.
        var shape: CommandWordShape {
            switch self {
            case .text(let text, _): .text(text)
            case .closure: .closure
            case .interpolated, .spread, .glob: .value
            }
        }

        /// As a program's word.
        var programWord: String {
            switch self {
            case .text(_, let placeholder), .closure(let placeholder),
                .interpolated(let placeholder):
                placeholder
            case .spread(let placeholder): "Spread(\(placeholder))"
            case .glob(let placeholder): "Glob(\(placeholder))"
            }
        }
    }

    /// What flows into the next stage.
    enum Flow {
        /// Nothing yet: the next stage is the first.
        case start
        /// The lines of the programs so far, which the Swift stages read as `$0`.
        case lines
        /// The one value the pipeline was fed, which may itself have the stage as a member.
        case value(String, TypeExpression)
        /// Items: a `ThrowingStream`, and what it gives.
        case items(String, TypeExpression)
    }

    /// Where the lines of the programs before the Swift stages go in what is written: the stages
    /// closure's `$0`, and in a trial a stream of no lines.
    static let lines = "#lines"

    let shell: Shell
    let expansion: ExpressionMacro.Expansion
    var runner: CommandRunner { shell.runner }
    var stream: TypeRef { shell.preludeTypes.stream }

    var stages: [WrittenStage] = []
    var from: String?
    var source: String?

    init(shell: Shell, expansion: ExpressionMacro.Expansion) throws {
        self.shell = shell
        self.expansion = expansion
        for argument in expansion.arguments {
            switch argument.label {
            case "from": from = argument.placeholder
            case "source": source = argument.placeholder
            case "stage", "program":
                guard case .text(let name) = argument.form else {
                    throw Self.error("a stage's name must be written out")
                }
                stages.append(WrittenStage(name: name, isProgram: argument.label == "program"))
            case let label?:
                guard !stages.isEmpty else { throw Self.error("'\(label):' before a stage") }
                let last = stages.count - 1
                switch label {
                case "environment": stages[last].environment.append(argument.placeholder)
                case "redirect": stages[last].redirects.append(argument.placeholder)
                case "spread": stages[last].words.append(.spread(argument.placeholder))
                case "glob": stages[last].words.append(.glob(argument.placeholder))
                case "call":
                    stages[last].call = (stages[last].call ?? []) + [(nil, argument.placeholder)]
                case _ where label.hasPrefix("call_"):
                    stages[last].call =
                        (stages[last].call ?? []) + [
                            (String(label.dropFirst(5)), argument.placeholder)
                        ]
                default: throw Self.error("#pipeline has no '\(label):'")
                }
            case nil:
                guard !stages.isEmpty else { throw Self.error("a word before a stage") }
                let word: Word =
                    switch argument.form {
                    case .text(let text): .text(text, argument.placeholder)
                    case .closure: .closure(argument.placeholder)
                    case .expression: .interpolated(argument.placeholder)
                    }
                stages[stages.count - 1].words.append(word)
            }
        }
    }

    /// The error a mistake in the pipeline is: the program's type error, at the pipeline.
    static func error(_ message: String) -> Diagnostic {
        Diagnostic(kind: .type, message: message)
    }

    // MARK: Expanding

    /// The `Pipeline` the stages are, as Swift.
    mutating func expand() throws -> String {
        var flow = Flow.start
        if let from { flow = .value(from, try expansion.type(of: from)) }

        var leading: [String] = []
        var trailing: [String] = []
        var redirects: [String] = []
        var environment: [String] = []
        // Whether a stage was found to be Swift, so a program after it reads its items.
        var swift = false

        for stage in stages {
            if !trailing.isEmpty || stage.isProgram {
                // After the programs that read the Swift stages' items, only programs: there is
                // one run of Swift stages.
                if !trailing.isEmpty, !stage.isProgram, try resolved(stage, flow: .lines) != nil {
                    throw Self.error(
                        "\(stage.name): a pipeline can only have one run of Swift stages for now"
                    )
                }
                if swift || !trailing.isEmpty {
                    trailing.append(program(stage))
                } else {
                    leading.append(program(stage))
                    if case .start = flow { flow = .lines }
                }
                continue
            }

            if let (expression, type) = try resolved(stage, flow: flow) {
                flow = try items(expression, of: type)
                swift = true
                redirects += stage.redirects
                environment += stage.environment
            } else if swift || from != nil {
                trailing.append(program(stage))
            } else {
                leading.append(program(stage))
                flow = .lines
            }
        }

        let sourceArgument = source.map { ", source: \($0)" } ?? ""
        let body: String
        switch flow {
        case .start, .lines:
            // Programs alone.
            return "Pipeline(\(leading.joined(separator: ", ")))"
        case .value(let value, _): body = "_ in \(value)"
        case .items(let items, _):
            body =
                (items.contains(Self.lines) ? "" : "_ in ") + "try "
                + items.replacingOccurrences(of: Self.lines, with: "$0")
        }

        var arguments =
            "[\(leading.joined(separator: ", "))], stages: { \(body) }, "
            + "[\(trailing.joined(separator: ", "))]"
        if !redirects.isEmpty {
            arguments += ", redirections: [\(redirects.joined(separator: ", "))]"
        }
        if let first = environment.first {
            arguments +=
                ", variables: "
                + environment.dropFirst().reduce(first) { "\($0).merging(\($1)) { $1 }" }
        }
        return "Pipeline(\(arguments)\(sourceArgument))"
    }

    /// A stage that is a program, as a `Command`.
    func program(_ stage: WrittenStage) -> String {
        var command =
            "Command(\(([Reader.string(literal: stage.name)] + stage.words.map(\.programWord)).joined(separator: ", ")))"
        if stage.isProgram { command += ".external()" }
        for variables in stage.environment { command += ".environment(\(variables))" }
        for redirect in stage.redirects { command += ".redirecting(\(redirect))" }
        return command
    }

    /// A stage's result, as the items the next stage reads.
    func items(_ expression: String, of type: TypeExpression) throws -> Flow {
        if case .named(let named) = type, named.reference == stream {
            return .items(expression, named.arguments.first ?? .any)
        }
        if let wrapped = type.optionalWrapped {
            return .items("item(ifPresent: \(expression))", wrapped)
        }
        // A sequence's elements; anything else is one item.
        let sequence = "items(of: \(expression))"
        if let itemsType = try? trialType(of: sequence),
            case .named(let named) = itemsType
        {
            return .items(sequence, named.arguments.first ?? .any)
        }
        return .items("item(\(expression))", type)
    }

    /// The type `source` would have in the macro's place.
    func trialType(of source: String) throws -> TypeExpression {
        try expansion.type(
            of: "try! "
                + source.replacingOccurrences(of: Self.lines, with: "ThrowingStream.of([String]())")
        )
    }

    // MARK: Resolving a stage

    /// A stage as Swift, and its type, if it is a member of what flows in or a function: looked up
    /// on the one value fed in, the items as they come, the items collected, each item, and as a
    /// function, in that order. A candidate is what it is if its words bind to it and the checker
    /// takes the call. Nil for a program.
    func resolved(_ stage: WrittenStage, flow: Flow) throws -> (String, TypeExpression)? {
        var failure: String?
        func attempt(_ source: String?) -> (String, TypeExpression)? {
            guard let source else { return nil }
            do {
                return (source, try trialType(of: source))
            } catch {
                failure = failure ?? error.message
                return nil
            }
        }

        let name = stage.name
        if case .start = flow {
            // The first stage: a function called once, with every word.
            guard let function = functions(named: name) else { return nil }
            return attempt(call(stage, function, excludingInput: false, input: nil))
        }

        // What the items are, as a stream, and what each is.
        let (items, element): (String, TypeExpression)
        switch flow {
        case .start: preconditionFailure("handled above")
        case .lines: (items, element) = (Self.lines, .string)
        case .items(let stream, let type): (items, element) = (stream, type)
        case .value(let value, let type):
            guard case .items(let stream, let each) = try self.items(value, of: type) else {
                preconditionFailure("items(_:of:) gives items")
            }
            (items, element) = (stream, each)
            if let found = attempt(member(stage, of: type, on: value)) { return found }
        }

        let receivers: [(TypeExpression, (String) -> String)] = [
            (.named(stream, [element]), { "\(items).\($0)" }),
            (.list(element), { "\(items).collected().\($0)" }),
            (element, { "\(items).compactMap { try $0.\($0) }" }),
        ]
        for (type, written) in receivers {
            if let found = attempt(member(stage, of: type).map(written)) { return found }
        }

        if let function = functions(named: name) {
            for source in functionCalls(stage, function, items: items, element: element) {
                if let found = attempt(source) { return found }
            }
        }

        // Something had the name and its words did not fit: that says what is wrong, unless the
        // name is also a program's.
        if let failure, !isProgram(name) { throw Self.error(failure) }
        return nil
    }

    /// The stage as a call of a member of `type`, written after the receiver's `.`: nil if the type
    /// has no such member, or the words do not bind to it.
    func member(
        _ stage: WrittenStage,
        of type: TypeExpression,
        on receiver: String? = nil
    ) -> String? {
        let members = expansion.members(of: type)
            .filter { symbol in
                guard symbol.name == stage.name else { return false }
                switch symbol {
                case .method(let method): return !method.isStatic && !method.isMutating
                case .property(let property): return !property.isStatic
                default: return false
                }
            }
        guard !members.isEmpty else { return nil }

        let methods = members.filter { $0.callable != nil }
        let written: String
        if stage.call == nil, stage.words.isEmpty, methods.count < members.count {
            written = stage.name
        } else if methods.isEmpty {
            return nil
        } else {
            let callee = Callee(
                name: stage.name,
                overloads: methods,
                receiver: nil,
                marks: shell.programKnowledge.scriptMarks
            )
            guard let called = call(stage, callee, excludingInput: false, input: nil) else {
                return nil
            }
            written = called
        }
        return receiver.map { "\($0).\(written)" } ?? written
    }

    /// The functions a name means, as a callee.
    func functions(named name: String) -> Callee? {
        let functions = expansion.declarations(named: name).filter { $0.callable != nil }
        guard !functions.isEmpty else { return nil }
        return Callee(
            name: name,
            overloads: functions,
            receiver: nil,
            marks: shell.programKnowledge.scriptMarks
        )
    }

    /// The ways a function stage can be called on the items: per item or with them all, as its
    /// input parameter takes them, the items' text converted if they are lines; or once, after
    /// them, if it takes none.
    func functionCalls(
        _ stage: WrittenStage,
        _ callee: Callee,
        items: String,
        element: TypeExpression
    ) -> [String] {
        guard let binding = try? bind(stage, callee, excludingInput: true) else { return [] }
        let parameters = callee.parameters[binding.overload]
        guard let input = parameters.first(where: \.isInput) else {
            // The stages before it run first; a program's lines are left unread.
            let called = call(stage, callee, excludingInput: true, input: nil)
            return called.map { ["\(items).drained { try \($0) }"] } ?? []
        }

        // Lines are text, converted as words are.
        var conversions: [(TypeExpression) -> String?] = [{ _ in nil }]
        if element == .string {
            conversions.append { type in Self.spelled(type).map { "try word($0, as: \($0).self)" } }
        }

        var calls: [String] = []
        for convert in conversions {
            if let (each, _) = CommandRunner.collection(input.type) {
                let all =
                    convert(each).map { "\(items).collected().map { \($0) }" }
                    ?? "\(items).collected()"
                if let called = call(stage, callee, excludingInput: true, input: all) {
                    calls.append(called)
                }
            } else {
                let one = convert(input.type) ?? "$0"
                if let called = call(stage, callee, excludingInput: true, input: one) {
                    calls.append("\(items).compactMap { try \(called) }")
                }
            }
        }
        return calls
    }

    // MARK: Words as arguments

    /// The overload a stage's words bind to.
    func bind(
        _ stage: WrittenStage,
        _ callee: Callee,
        excludingInput: Bool
    ) throws -> CommandLineBinding {
        try runner.bindCommandLine(
            stage.words.map(\.shape),
            to: callee,
            excludingInput: excludingInput
        )
    }

    /// A call of the callee with the stage's arguments (as written in parentheses, or its words
    /// bound to its parameters), and `input` given to the parameter a pipe feeds: nil if its words
    /// do not bind.
    func call(
        _ stage: WrittenStage,
        _ callee: Callee,
        excludingInput: Bool,
        input: String?
    ) -> String? {
        if let written = stage.call {
            let arguments = written.map { ($0.label.map { "\($0): " } ?? "") + $0.placeholder }
            return "\(callee.name)(\(arguments.joined(separator: ", ")))"
        }
        guard let binding = try? bind(stage, callee, excludingInput: excludingInput) else {
            return nil
        }

        var arguments: [String] = []
        for parameter in callee.parameters[binding.overload] {
            let label = parameter.label.map { "\($0): " } ?? ""
            if parameter.isInput, excludingInput {
                if let input { arguments.append(label + input) }
                continue
            }
            switch binding.assigned[parameter.name] {
            case .words(let pieces)?:
                if parameter.picksFields {
                    let fields = pieces.compactMap(\.text).map { "\($0): $0.\($0)" }
                    arguments.append(label + "{ (\(fields.joined(separator: ", "))) }")
                } else if parameter.isVariadic {
                    let written = pieces.map { argument($0, in: stage, as: parameter.type) }
                    arguments.append(label + written.joined(separator: ", "))
                } else if let (element, _) = CommandRunner.collection(parameter.type) {
                    let written = pieces.map { argument($0, in: stage, as: element) }
                    arguments.append(label + "[\(written.joined(separator: ", "))]")
                } else if let piece = pieces.first {
                    arguments.append(label + argument(piece, in: stage, as: parameter.type))
                }
            case .flag(let on)?:
                arguments.append(label + "\(on)")
            case .omitted?:
                if parameter.type.isBool {
                    arguments.append(label + "false")
                } else if CommandRunner.collection(parameter.type) != nil {
                    arguments.append(label + "[]")
                } else if parameter.type.optionalWrapped != nil {
                    arguments.append(label + "nil")
                }
            case .defaulted?, nil:
                break
            }
        }
        return "\(callee.name)(\(arguments.joined(separator: ", ")))"
    }

    /// A word as the argument of a parameter of `type`: text as the type reads it, a closure or a
    /// value as itself.
    func argument(
        _ piece: CommandLineBinding.Piece,
        in stage: WrittenStage,
        as type: TypeExpression
    ) -> String {
        let word = stage.words[piece.word]
        guard let text = piece.text else {
            switch word {
            case .closure(let placeholder), .spread(let placeholder): return placeholder
            case .interpolated(let placeholder), .glob(let placeholder), .text(_, let placeholder):
                return Self.spelled(type).map { "word(\(placeholder), as: \($0).self)" }
                    ?? placeholder
            }
        }

        let literal = Reader.string(literal: text)
        if case .named(let named) = type, named.reference == .keyPath { return "\\." + text }
        if case .parameter = type { return literal }
        if type == .string || type == .any { return literal }
        if type.isBool, text == "true" || text == "false" { return text }
        return Self.spelled(type).map { "word(\(literal), as: \($0).self)" } ?? literal
    }

    /// A type as Swift writes it, for `word(_:as:)`: a named type without arguments, an
    /// optional's wrapped type (a word is never nil).
    static func spelled(_ type: TypeExpression) -> String? {
        guard case .named(let named) = type.optionalWrapped ?? type, named.arguments.isEmpty else {
            return nil
        }
        return named.reference.name
    }

    /// Whether a name is a builtin or a program on the path.
    func isProgram(_ name: String) -> Bool {
        runner.services.hasBuiltin(named: name) || runner.findExecutable(name) != nil
    }
}

extension Error {
    /// What went wrong, as a diagnostic says it.
    fileprivate var message: String { (self as? Diagnostic)?.message ?? "\(self)" }
}
