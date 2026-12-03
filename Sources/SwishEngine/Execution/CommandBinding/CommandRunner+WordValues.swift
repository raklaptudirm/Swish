import Swiit

extension CommandRunner {
    /// A word of text as a value of `type`: an enum's case by its name (`directory` or
    /// `.directory`) or raw value, a Swift type by its own initializer from text (`5` for an `Int`,
    /// a path for a `FilePath`), a key path by the field names (`size`, `owner.name`), and anything
    /// else by being text, as `String`, `Any` and a type parameter are. Nil if the word is not one.
    func value(forWord text: String, as type: TypeExpression) -> Value? {
        // A type parameter, which text satisfies.
        if case .parameter = type { return Value(text) }
        guard case .named(let named) = type else { return nil }
        let reference = named.reference, arguments = named.arguments

        if reference == .any { return Value(text) }
        if reference == .keyPath {
            return Value(keyPath: text.split(separator: ".").map(String.init))
        }
        if reference == .optional, arguments.count == 1 {
            return value(forWord: text, as: arguments[0])
        }

        guard let symbol = reference.symbol(in: interpreter) else { return nil }
        if symbol.kind == .enumeration {
            return enumCase(from: text, of: type, reference: reference)
        }

        // The word as a text literal of the type, as Swift reads `let c: Character = "x"`; then an
        // initializer that cannot fail on text.
        if let literal = interpreter.textLiteral(text, as: type) { return literal }
        // The initializer takes the word as its own parameter type is made from it: a `Substring`
        // by its text literal, since Swift does not turn a `String` into one.
        guard let parameter = textInitializer(of: type),
            let argument = value(forWord: text, as: parameter.type)
        else { return nil }

        let made = try? interpreter.call(
            reference.name,
            arguments: [(label: parameter.label, value: argument)]
        )
        return made == .nothing ? nil : made
    }

    /// Whether a word can be a value of `type` at all: an enum, a Swift type text can be, a key
    /// path, or anything text satisfies. (`word(_:as:)` says whether one word is.)
    func acceptsWords(as type: TypeExpression) -> Bool {
        if case .parameter = type { return true }
        guard case .named(let named) = type else { return false }
        let reference = named.reference, arguments = named.arguments

        if reference == .any || reference == .keyPath { return true }
        if reference == .optional, arguments.count == 1 { return acceptsWords(as: arguments[0]) }

        guard let symbol = reference.symbol(in: interpreter) else { return false }
        if symbol.kind == .enumeration { return true }

        return hasTextInitializer(type)
    }

    /// The parameter of an initializer a Swift type is made from text with, which cannot trap on
    /// any text: a failable one taking an unlabeled `String` or `Substring`, or Swift's
    /// `init(stringLiteral:)`, for which every text is valid. (`Character("ab")`, not failable,
    /// traps, and a word is tried against many parameters before one takes it.)
    private func textInitializer(of type: TypeExpression) -> Symbol.Parameter? {
        let candidates = textInitializers(of: type)
            .filter { initializer, parameter in
                if parameter.label == "stringLiteral" { return true }
                guard parameter.label == nil,
                    case .named(let result) = initializer.signature.returns
                else {
                    return false
                }
                return result.reference == .optional
            }

        // `String` before `Substring`: a `String` has the last too, and `init(_: Any)` makes it
        // ambiguous.
        let preferred = candidates.sorted { $0.1.type == .string && $1.1.type != .string }
        return preferred.first?.1
    }

    /// Whether a word can be a value of a Swift type at all: it has one of those initializers, or
    /// is a type Swift writes as a single-character literal (`Character`), which `textLiteral` makes.
    /// The literal protocols are told by their requirements, the initializers named here, as
    /// `conforms(to:)` doesn't yet tell them apart for a Swift type.
    private func hasTextInitializer(_ type: TypeExpression) -> Bool {
        textInitializer(of: type) != nil
            || type.members(in: interpreter)
                .contains { symbol in
                    guard case .initializer(let initializer) = symbol else { return false }
                    let parameters = initializer.signature.parameters
                    return parameters.count == 1
                        && ["extendedGraphemeClusterLiteral", "unicodeScalarLiteral"]
                            .contains(parameters[0].label)
                }
    }

    /// The initializers of a Swift type that take one `String` or `Substring`, or its literal.
    private func textInitializers(
        of type: TypeExpression
    ) -> [(Symbol.Initializer, Symbol.Parameter)] {
        type.members(in: interpreter)
            .compactMap { symbol in
                guard case .initializer(let initializer) = symbol,
                    initializer.signature.parameters.count == 1
                else { return nil }

                let parameter = initializer.signature.parameters[0]
                guard
                    parameter.type == .string
                        || (parameter.type == CommandRunner.substring && parameter.label == nil)
                else {
                    return nil
                }
                return (initializer, parameter)
            }
    }

    /// The case of the enum `reference` a word names, by its name or its raw value: `.directory`,
    /// `directory`, or `d` for `case directory = "d"`.
    private func enumCase(from text: String, of type: TypeExpression, reference: TypeRef) -> Value?
    {
        let name = text.hasPrefix(".") ? String(text.dropFirst()) : text
        let cases = type.members(in: interpreter)
            .compactMap { symbol -> (Symbol.EnumCase, Value?)? in
                guard case .enumCase(let enumCase) = symbol, enumCase.payload.isEmpty else {
                    return nil
                }
                return (enumCase, enumCase.rawValue)
            }

        let named = cases.first { $0.0.name == name }
        let chosen = named ?? cases.first { $0.1?.description == text }
        return chosen.flatMap { reference.enumCase(named: $0.0.name, in: interpreter) }
    }
}

extension CommandRunner {
    fileprivate static let substring = TypeExpression.named(TypeRef(nativeType: "Substring"))
}
