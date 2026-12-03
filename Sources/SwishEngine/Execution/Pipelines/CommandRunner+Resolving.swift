import Foundation
import Swiit

// What a stage is, decided from what flows into it, when it flows. The front end emits
// `Command("sorted")` and nothing about the type; here the first item says what the items are, and
// the forms are looked up in the order the checker looked (the items as they come, the prelude's
// sequence methods, the items collected, a method of each item, each item's Swift members), then a
// function, then a program. Binding the stage's words to a candidate decides whether it fits.

/// What a stage is called on: the items collected, the items as they come, each item, or the one
/// value.
enum StageReceiver: Equatable, Sendable {
    case collected, stream, each, value
}

/// A stage whose name may be a method of what flows in, kept until the first item arrives to tell.

struct DeferredStage {
    var name: String
    var arguments: [CommandArgument]
    var redirects: [ResolvedRedirect]
    var environment: [(String, String)]
    /// What it is if no form of a method fits: a function, or a program.
    var fallback: () throws -> Stage
}

/// A method whose generic constraint the items do not meet, which reads as an error and not as

/// a method that does not fit.

private struct ConstraintFailure: Error { var message: String }

extension CommandRunner {
    /// The stage `deferred` is, fed by `upstream`, and the stream to read in its place (the first
    /// item put back). `single`: the one value the pipeline started from, when it isn't a sequence.
    func resolve(
        _ deferred: DeferredStage,
        upstream: ValueStream,
        single: Value?
    ) throws -> (stage: Stage, upstream: ValueStream) {
        let first = try upstream.next()
        var pending = first
        let replay = ValueStream {
            if let item = pending {
                pending = nil
                return item
            }
            return try upstream.next()
        }
        let name = deferred.name
        let element = first.map(interpreter.typeExpression(of:)) ?? .any

        func function(_ callee: Callee) -> Stage {
            .function(
                callee,
                deferred.arguments,
                redirects: deferred.redirects,
                environment: deferred.environment
            )
        }

        var candidates: [() -> Stage?] = []
        // The one value a pipeline started from: its own members.
        if let single, preludeTypes.reader(of: single) == nil {
            candidates.append {
                self.stageCallee(
                    name,
                    of: self.interpreter.typeExpression(of: single),
                    receiver: .value
                )
                .map(function)
            }
        }
        candidates.append {
            self.stageCallee(
                name,
                of: .named(self.preludeTypes.stream, [element]),
                receiver: .stream
            )
            .map(function)
        }
        // The items collected: what every sequence has, and the list's own.
        candidates.append {
            self.stageCallee(name, of: .list(element), receiver: .collected).map(function)
        }
        // A member of each item's type: a struct's method, an object's, a Swift type's.
        if first != nil, !element.isUnknown {
            candidates.append {
                self.stageCallee(name, of: element, receiver: .each, includingMutating: true)
                    .map(function)
            }
        }

        var firstFailure: Error?
        for candidate in candidates {
            guard let stage = candidate() else { continue }
            // It fits if its words bind to it: a stage is built to find out.
            if case .function(let callee, let args, _, _) = stage {
                // A stage written as a call is bound as a call is: by the labels and types of its
                // arguments.
                let written = args.compactMap { argument -> (label: String?, value: Value)? in
                    if case .call(let call) = argument { call } else { nil }
                }
                do {
                    if !written.isEmpty {
                        guard
                            callee.overloads.contains(where: { arguments(written, for: $0) != nil })
                        else {
                            throw RuntimeError("\(name): no overload accepts these arguments")
                        }
                        return (stage, replay)
                    }
                    let shapes = args.map { argument -> CommandWordShape in
                        if case .text(let text) = argument { .text(text) } else { .closure }
                    }
                    let binding = try bindCommandLine(shapes, to: callee, excludingInput: true)
                    // `[K.a] | sorted` needs its Element to be Comparable.
                    if first != nil, !element.isUnknown,
                        let missing =
                            (callee.overloads[binding.overload].callable?.signature.generics ?? [])
                            .first(where: { $0.name == "Element" })?
                            .constraints
                            .compactMap({ constraint -> String? in
                                guard case .conforms(.named(let named)) = constraint else {
                                    return nil
                                }
                                let proto = named.reference
                                return element.conforms(to: proto, in: self.interpreter)
                                    ? nil : proto.description
                            })
                            .first
                    {
                        throw ConstraintFailure(
                            message: "\(name) needs Element to be \(missing), and \(element) isn't"
                        )
                    }
                } catch let failure as ConstraintFailure {
                    throw RuntimeError(failure.message)
                } catch {
                    firstFailure = firstFailure ?? error
                    continue
                }
            }
            return (stage, replay)
        }
        // Something was a method of that name and its words did not fit: that says what is wrong,
        // unless the name is also a function or a program, which then is what it is.
        let fallback = try? deferred.fallback()
        if let firstFailure {
            switch fallback {
            case .function?: break
            case .external(let argv, _, _, _)?
            where services.hasBuiltin(named: argv[0]) || findExecutable(argv[0]) != nil: break
            default: throw firstFailure
            }
        }
        return (try deferred.fallback(), replay)
    }
}

extension CommandRunner {
    /// The arguments of a stage written as a call as the function takes them, or nil if it can't:
    /// by their labels, each as its parameter's type. A text is also read as a text literal of that
    /// type (`split(separator: " ")`), as Swift reads the literal it was: a stage's arguments are
    /// made before its function is known.
    func arguments(
        _ arguments: [(label: String?, value: Value)],
        for symbol: Symbol
    ) -> [(label: String?, value: Value)]? {
        guard let parameters = symbol.callable?.signature.parameters else { return nil }
        var next = 0
        var given: Set<String> = []
        var taken: [(label: String?, value: Value)] = []
        for argument in arguments {
            guard
                let index = parameters[next...].firstIndex(where: { $0.label == argument.label })
                    ?? parameters.firstIndex(where: {
                        $0.arity == .variadic && $0.label == argument.label
                    })
            else { return nil }
            let parameter = parameters[index]
            guard let value = self.argument(argument.value, as: parameter.type) else { return nil }
            taken.append((argument.label, value))
            given.insert(parameter.name)
            next = parameter.arity == .variadic ? index : index + 1
        }
        guard parameters.allSatisfy({ given.contains($0.name) || $0.arity != .required }) else {
            return nil
        }
        return taken
    }

    /// `value` as a parameter of `type` takes it, a text also as a text literal of the type.
    private func argument(_ value: Value, as type: TypeExpression) -> Value? {
        if type.isUnknown { return value }
        if let converted = interpreter.converted(value, to: type) { return converted }
        guard let text = try? String(value) else { return nil }
        return interpreter.textLiteral(text, as: type)
    }
}
