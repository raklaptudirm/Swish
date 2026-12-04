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
        var name: Name
        /// `^name`: a program, whatever else has the name.
        var isExternal: Bool
        var words: [Word] = []
        /// The arguments written in parentheses, by label and placeholder.
        var call: [(label: String?, placeholder: String)]?
        var environment: [String] = []
        var redirects: [String] = []
        /// Whether a redirect gives it a file's lines to read (`input:`).
        var readsFile = false

        /// What a stage is called.
        enum Name {
            /// Written out: what it names is found as the program is checked.
            case written(String)
            /// A value's text, by its placeholder: known only when it runs, so a program's.
            case computed(String)
        }

        /// The name, if it is written out.
        var written: String? {
            if case .written(let name) = name { name } else { nil }
        }

        /// Whether it can only be a program.
        var isProgram: Bool { isExternal || written == nil }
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
        /// The one value fed in, whose type comes from where it goes (an empty literal's), and why
        /// it has none of its own: only a function that takes it whole can be the stage.
        case untyped(String, Diagnostic)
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
                let name: WrittenStage.Name =
                    if case .text(let text) = argument.form {
                        .written(text)
                    } else {
                        .computed(argument.placeholder)
                    }
                stages.append(WrittenStage(name: name, isExternal: argument.label == "program"))
            case let label?:
                guard !stages.isEmpty else { throw Self.error("'\(label):' before a stage") }
                let last = stages.count - 1
                switch label {
                case "environment": stages[last].environment.append(argument.placeholder)
                case "redirect": stages[last].redirects.append(argument.placeholder)
                case "input":
                    stages[last].redirects.append(argument.placeholder)
                    stages[last].readsFile = true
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
        if let from {
            do {
                flow = .value(from, try expansion.type(of: from))
            } catch {
                flow = .untyped(from, error)
            }
        }

        var leading: [String] = []
        var trailing: [String] = []
        // Each Swift stage's redirects.
        var redirects: [[String]] = []
        var environment: [String] = []
        // Whether a stage was found to be Swift, so a program after it reads its items.
        var swift = false
        // The last Swift stage's result as it is, which is what the pipeline gives when no program
        // reads it: the run makes its items as `items(of:)` would.
        var result: String?

        for stage in stages {
            // A first stage that reads a file reads its lines, as one after a program would.
            if stage.readsFile, case .start = flow { flow = .lines }
            if !trailing.isEmpty || stage.isProgram {
                // After the programs that read the Swift stages' items, only programs: there is
                // one run of Swift stages.
                if !trailing.isEmpty, !stage.isProgram, try resolved(stage, flow: .lines) != nil {
                    throw Self.error(
                        "\(stage.written ?? ""): a pipeline can only have one run of Swift stages for now"
                    )
                }
                if swift || !trailing.isEmpty {
                    trailing.append(try program(stage))
                } else {
                    leading.append(try program(stage))
                    if case .start = flow { flow = .lines }
                }
                continue
            }

            if let (expression, type) = try resolved(stage, flow: flow) {
                flow = try items(expression, of: type)
                result = expression
                swift = true
                redirects.append(stage.redirects)
                environment += stage.environment
            } else if swift || from != nil {
                trailing.append(try program(stage))
            } else {
                leading.append(try program(stage))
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
        case .untyped(_, let error): throw error
        case .items(let items, _):
            let given = trailing.isEmpty ? result ?? items : items
            body =
                (given.contains(Self.lines) ? "" : "_ in ") + "try "
                + given.replacingOccurrences(of: Self.lines, with: "$0")
        }

        var arguments =
            "[\(leading.joined(separator: ", "))], stages: { \(body) }, "
            + "[\(trailing.joined(separator: ", "))]"
        if redirects.contains(where: { !$0.isEmpty }) {
            let lists = redirects.map { "[\($0.joined(separator: ", "))]" }
            arguments += ", redirections: [\(lists.joined(separator: ", "))]"
        }
        if let first = environment.first {
            arguments +=
                ", variables: "
                + environment.dropFirst().reduce(first) { "\($0).merging(\($1)) { $1 }" }
        }
        return "Pipeline(\(arguments)\(sourceArgument))"
    }

    /// A stage that is a program, as a `Command`: an error if it has what a program can't take.
    func program(_ stage: WrittenStage) throws -> String {
        let hasClosure = stage.words.contains { if case .closure = $0 { true } else { false } }
        if stage.call != nil || hasClosure, let name = stage.written {
            throw Self.error(
                "\(name) isn't a method or a function, and a program can't take a closure or (…)"
            )
        }
        let name =
            switch stage.name {
            case .written(let name): Reader.string(literal: name)
            case .computed(let placeholder): placeholder
            }
        let words = [name] + stage.words.map(\.programWord)
        var command = "Command(\(words.joined(separator: ", ")))"
        if stage.isExternal { command += ".external()" }
        for variables in stage.environment { command += ".environment(\(variables))" }
        for redirect in stage.redirects { command += ".redirecting(\(redirect))" }
        return command
    }

    /// A stage's result, as the items the next stage reads: as the overload of `items(of:)` its
    /// type picks says.
    func items(_ expression: String, of type: TypeExpression) throws -> Flow {
        if case .named(let named) = type, named.reference == stream {
            return .items(expression, named.arguments.first ?? .any)
        }
        // A call that gives nothing has no items, which the run finds when it reads them.
        if type == .void { return .items(expression, .void) }
        let items = "items(of: \(expression))"
        let itemsType = try trialType(of: items)
        guard case .named(let named) = itemsType, named.reference == stream else {
            throw Self.error("items(of:) gives \(itemsType), not a stream")
        }
        return .items(items, named.arguments.first ?? .any)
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
        func attempt(_ source: @autoclosure () throws -> String?) -> (String, TypeExpression)? {
            do {
                guard let source = try source() else { return nil }
                return (source, try trialType(of: source))
            } catch {
                failure = failure ?? error.message
                return nil
            }
        }

        guard let name = stage.written else { return nil }
        // A function shadows the program of its name, so words it does not take are a mistake.
        func shadowed() throws -> (String, TypeExpression)? {
            if let failure { throw Self.error(failure) }
            return nil
        }

        // `--help` on a function shows it, as `help` does.
        if let function = functions(named: name),
            runner.helpRequested(stage.words.map(\.shape), for: function)
        {
            return attempt("help(\(Reader.string(literal: name)))")
        }
        if case .start = flow {
            // The first stage: a function called once, with every word.
            guard let function = functions(named: name) else { return nil }
            if let found = attempt(try call(stage, function, excludingInput: false, input: nil)) {
                return found
            }
            return try shadowed()
        }

        if case .untyped(let value, let error) = flow {
            // A function stage given the value whole, which types it.
            guard let function = functions(named: name),
                let found = attempt(try call(stage, function, excludingInput: true, input: value))
            else { throw error }
            return found
        }

        // What the items are, as a stream, and what each is, and the types a member is looked up on.
        let (items, element): (String, TypeExpression)
        var types: [TypeExpression] = []
        switch flow {
        case .start, .untyped: preconditionFailure("handled above")
        case .lines: (items, element) = (Self.lines, .string)
        case .items(let stream, let type): (items, element) = (stream, type)
        case .value(let value, let type):
            guard case .items(let stream, let each) = try self.items(value, of: type) else {
                preconditionFailure("items(_:of:) gives items")
            }
            (items, element) = (stream, each)
            types.append(type)
            if let found = attempt(try member(stage, of: type, on: value)) { return found }
        }

        let receivers: [(TypeExpression, (String) -> String)] = [
            (.named(stream, [element]), { "\(items).\($0)" }),
            (.list(element), { "\(items).collected().\($0)" }),
            (element, { "\(items).compactMap { try $0.\($0) }" }),
        ]
        for (type, written) in receivers {
            types.append(type)
            if let found = attempt(try member(stage, of: type).map(written)) { return found }
        }

        if let function = functions(named: name) {
            // What the function says is wrong, not what a member did.
            failure = nil
            do {
                for source in try functionCalls(stage, function, items: items, element: element) {
                    if let found = attempt(source) { return found }
                }
            } catch {
                failure = failure ?? error.message
            }
            return try shadowed()
        }

        // A mutating method can't change what flows in, which is no variable.
        let mutating = types.contains { type in
            expansion.members(of: type)
                .contains {
                    if case .method(let method) = $0 {
                        method.name == name && method.isMutating
                    } else {
                        false
                    }
                }
        }
        if mutating, failure == nil {
            failure =
                "\(name) is mutating, and what flows into a stage isn't a variable it can change"
        }

        // A member had the name and its words did not fit: that says what is wrong, unless the
        // name is also a program's.
        if let failure, !isProgram(name) { throw Self.error(failure) }
        return nil
    }

    /// The stage as a call of a member of `type`, written after the receiver's `.`: nil if the type
    /// has no such member, and an error if the words do not bind to it.
    func member(
        _ stage: WrittenStage,
        of type: TypeExpression,
        on receiver: String? = nil
    ) throws -> String? {
        guard let name = stage.written else { return nil }
        let members = expansion.members(of: type)
            .filter { symbol in
                guard symbol.name == name else { return false }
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
            written = name
        } else if methods.isEmpty {
            return nil
        } else {
            let callee = Callee(
                name: name,
                overloads: methods,
                marks: shell.programKnowledge.scriptMarks
            )
            guard let called = try call(stage, callee, excludingInput: false, input: nil) else {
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
            marks: shell.programKnowledge.scriptMarks
        )
    }

    /// The ways a function stage can be called on the items: per item or with them all, as its
    /// input parameter takes them, the items' text converted if they are lines; or once, after
    /// them, if it takes none. An error if the words do not bind to it.
    func functionCalls(
        _ stage: WrittenStage,
        _ callee: Callee,
        items: String,
        element: TypeExpression
    ) throws -> [String] {
        let binding = try bind(stage, callee, excludingInput: true)
        let parameters = callee.parameters[binding.overload]
        guard let input = parameters.first(where: \.isInput) else {
            // The stages before it run first; a program's lines are left unread.
            let called = try call(stage, callee, excludingInput: true, input: nil)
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
                if let called = try call(stage, callee, excludingInput: true, input: all) {
                    calls.append(called)
                }
            } else {
                let one = convert(input.type) ?? "$0"
                if let called = try call(stage, callee, excludingInput: true, input: one) {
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
        // An enum the program declares has no cases when it is checked: a word for one is read
        // against the cases the checker knows.
        var members: [String: [Symbol]] = [:]
        for parameter in callee.parameters.joined() {
            let element = CommandRunner.collection(parameter.type)?.element
            for type in [parameter.type, element].compactMap(\.self) {
                guard case .named(let named) = type.optionalWrapped ?? type else { continue }
                members[named.reference.name] = expansion.members(of: .named(named.reference, []))
            }
        }
        let known = shell.programKnowledge.staticMembers
        shell.programKnowledge.staticMembers = known.merging(members) { old, _ in old }
        defer { shell.programKnowledge.staticMembers = known }

        return try runner.bindCommandLine(
            stage.words.map(\.shape),
            to: callee,
            excludingInput: excludingInput
        )
    }

    /// A call of the callee with the stage's arguments (as written in parentheses, or its words
    /// bound to its parameters), and `input` given to the parameter a pipe feeds: an error if its
    /// words do not bind, and nil if Swift can't pass them as they bound.
    func call(
        _ stage: WrittenStage,
        _ callee: Callee,
        excludingInput: Bool,
        input: String?
    ) throws -> String? {
        if let written = stage.call {
            let arguments = written.map { ($0.label.map { "\($0): " } ?? "") + $0.placeholder }
            return "\(callee.name)(\(arguments.joined(separator: ", ")))"
        }
        let binding = try bind(stage, callee, excludingInput: excludingInput)

        // The overload the words bind to first; then the others, for a word Swift can't pass to
        // it (a glob's paths to a variadic parameter, which an overload taking an array can take).
        let others = callee.overloads.indices.filter { $0 != binding.overload }
        for overload in [binding.overload] + others {
            var one = callee
            one.overloads = [callee.overloads[overload]]
            var bound = binding
            bound.overload = 0
            guard
                let binding = overload == binding.overload
                    ? bound : try? bind(stage, one, excludingInput: excludingInput),
                let called = call(stage, one, binding, excludingInput: excludingInput, input: input)
            else { continue }
            return called
        }
        return nil
    }

    /// A call of the callee's overload the words bound to, or nil if Swift can't pass a word to the
    /// parameter it bound to.
    func call(
        _ stage: WrittenStage,
        _ callee: Callee,
        _ binding: CommandLineBinding,
        excludingInput: Bool,
        input: String?
    ) -> String? {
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
                    guard !pieces.contains(where: { isCountedWhenRun($0, in: stage) }) else {
                        return nil
                    }
                    let written = pieces.map { argument($0, in: stage, as: parameter.type) }
                    arguments.append(label + written.joined(separator: ", "))
                } else if let (element, _) = CommandRunner.collection(parameter.type) {
                    arguments.append(label + array(pieces, in: stage, of: element))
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

    /// Whether a word is as many words as it gives when it runs: a glob, or a spread.
    func isCountedWhenRun(_ piece: CommandLineBinding.Piece, in stage: WrittenStage) -> Bool {
        switch stage.words[piece.word] {
        case .glob, .spread: piece.text == nil
        case .text, .closure, .interpolated: false
        }
    }

    /// Words as an array of `element`: a written word one element, a glob its paths and a spread
    /// its items, as text the element type reads.
    func array(
        _ pieces: [CommandLineBinding.Piece],
        in stage: WrittenStage,
        of element: TypeExpression
    ) -> String {
        let converted =
            element == .string || element == .any
            ? "" : Self.spelled(element).map { ".map { try word($0, as: \($0).self) }" } ?? ""

        var parts: [String] = []
        var written: [String] = []
        func flush() {
            if !written.isEmpty { parts.append("[\(written.joined(separator: ", "))]") }
            written = []
        }
        for piece in pieces {
            switch (isCountedWhenRun(piece, in: stage), stage.words[piece.word]) {
            case (true, .glob(let pattern)):
                flush()
                parts.append("Glob(\(pattern)).paths()" + converted)
            case (true, let word):
                flush()
                parts.append(
                    "items(of: \(word.placeholder)).collected().map { shellText($0) }" + converted
                )
            case (false, _):
                written.append(argument(piece, in: stage, as: element))
            }
        }
        flush()
        return parts.isEmpty ? "[]" : parts.joined(separator: " + ")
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
            case .glob(let pattern):
                let path = "Glob(\(pattern)).path()"
                return Self.spelled(type).map { "word(\(path), as: \($0).self)" } ?? path
            case .interpolated(let placeholder), .text(_, let placeholder):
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
