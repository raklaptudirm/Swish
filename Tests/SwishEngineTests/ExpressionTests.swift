import Swiit
import Testing

@testable import SwishEngine

private func output(_ source: String, in shell: Shell = Shell()) throws -> String {
    try onLargeStack { try shell.runner.capturing { shell.enter(source) } }
}

/// The syntax or type error that stops `source` before it runs, or nil.
private func checkError(_ source: String) -> String? {
    let shell = Shell()
    switch shell.prepare(source) {
    case .success: return nil
    case .failure(let diagnostic):
        return diagnostic.isSyntax
            ? "syntax error: \(diagnostic.message)" : "error: \(diagnostic.message)"
    }
}

@Test func functionsAndTypesCanBeUsedBeforeTheirDeclarations() throws {
    // At the top, calling before the declaration too, as in Swift's main.swift.
    #expect(
        try output(
            """
            a()
            func a() -> Int { b() + 1 }
            func b() -> Int { 41 }
            hello Rak
            func hello(_ name: String) { echo "hi \\(name)" }
            Point(x: 2).x
            struct Point { let x: Int }
            Kind.b
            enum Kind { case a, b }
            """
        ) == "42\nhi Rak\n2\nKind.b\n"
    )
    // In a function body, and after its return.
    #expect(
        try output(
            """
            func outer() -> Int {
                return inner() * 2
                func inner() -> Int { 21 }
            }
            outer()
            """
        ) == "42\n"
    )
    // Only at the start of a statement: here `func` is just a word.
    #expect(try output("echo func x") == "func x\n")
}

@Test func unquotedListsSpreadIntoArguments() throws {
    let xs = #"let xs = ["-n", "a b"]; "#
    #expect(try output(xs + #"printf "%s|" $xs; echo"#) == "-n|a b|\n")
    #expect(try output(xs + #"printf "%s|" \(xs); echo"#) == "-n|a b|\n")
    // Quoted, or part of a longer word, it's one argument as it's written.
    #expect(try output(xs + #"printf "%s|" "$xs"; echo"#) == "[\"-n\", \"a b\"]|\n")
    #expect(try output(xs + #"printf "%s|" x$xs; echo"#) == "x[\"-n\", \"a b\"]|\n")
    // An empty list is no arguments at all.
    #expect(try output(#"let none: [String] = []; printf "%s|" a $none b; echo"#) == "a|b|\n")
    // Into a function, as a list it takes: how many words there are is known only when it runs.
    #expect(
        try output(
            #"func joined(_ parts: [String]) { print(parts.joined(separator: "+")) }; let ab = ["p", "q"]; joined $ab"#
        ) == "p+q\n"
    )
}

@Test func conditionalExpressions() throws {
    #expect(
        try output(#"let n = 5; n > 3 ? "big" : "small"; let s = n > 9 ? "big" : "small"; s"#)
            == "\"big\"\n\"small\"\n"
    )
    // Right-associative, and inside other expressions.
    #expect(
        try output(#"true ? false ? "a" : "b" : "c"; [1, 2].map { $0 == 1 ? "one" : "more" }"#)
            == "\"b\"\n[\"one\", \"more\"]\n"
    )
    #expect(try output(#"echo "\(1 < 2 ? "yes" : "no")""#) == "yes\n")
    // `if` as an expression, with else if, if let, and as a function's body.
    #expect(
        try output(
            """
            let n = 5
            let parity = if n % 2 == 0 { "even" } else if n > 4 { "odd, big" } else { "odd" }
            parity
            let missing: Int? = nil
            let got = if let v = missing { v } else { -1 }
            got
            func sign(_ x: Int) -> String {
                if x < 0 { "negative" } else if x == 0 { "zero" } else { "positive" }
            }
            sign(-2); sign(3)
            """
        ) == "\"odd, big\"\n-1\n\"negative\"\n\"positive\"\n"
    )
    // The type is both branches': nil makes an optional, a context gives Double or an enum.
    #expect(
        try output("let m = 1 > 2 ? 1 : nil; m ?? 0; let d: Double = true ? 1 : 2.5; d")
            == "0\n1.0\n"
    )
    // A `?` without space around it is still optional chaining, try? and Int?.
    #expect(
        try output("let o: Int? = 3; o?.description; let t = try? $(true); t != nil")
            == "\"3\"\ntrue\n"
    )

    #expect(
        checkError(#"let z = true ? 1 : "a""#)
            == "error: an if expression's branches must have one type, not Int and String"
    )
    #expect(checkError("let z = 3 ? 1 : 2") == "error: a condition must be a Bool, not Int")
    #expect(
        checkError("let z = if true { 1 }")?
            .hasPrefix("syntax error: an if expression needs an else") == true
    )
    // A command is an expression too, whose value is how it ended.
    #expect(
        checkError("let z = if true { ls } else { 2 }")
            == "error: an if expression's branches must have one type, not Status and Int"
    )
}

@Test func guardStatements() throws {
    #expect(
        try output(
            """
            func tilde(_ path: String, _ home: String?) -> String {
                guard let home = home else { return path }
                guard path.hasPrefix(home) else { return path }
                return "~" + String(path.dropFirst(home.count))
            }
            tilde("/u/me/src", "/u/me"); tilde("/u/me/src", nil); tilde("/opt", "/u/me")
            enum R { case ok(Int), failed }
            func doubled(_ r: R) -> Int {
                guard case .ok(let n) = r else { return -1 }
                return n * 2
            }
            doubled(.ok(21)); doubled(.failed)
            for x in [1, 2, 3, 4] {
                guard x % 2 == 0 else { continue }
                echo $x
            }
            guard test -d / else { exit 1 }
            let maybe: Int? = 5
            guard let m = maybe else { exit 1 }
            m + 1
            """
        ) == "\"~/src\"\n\"/u/me/src\"\n\"/opt\"\n42\n-1\n2\n4\n6\n"
    )
    // The else must leave; what it binds must be an optional.
    #expect(
        checkError("guard true else { echo no }")
            == "error: guard's else must not carry on: end it with return, break, continue or exit"
    )
    #expect(
        checkError("guard let q = 5 else { exit 1 }")
            == "error: 'let' in a condition unwraps an optional, but this is Int"
    )
    #expect(
        checkError("guard true { exit 1 }")?
            .hasPrefix("syntax error: expected 'else' after guard's condition, found '{'") == true
    )
}

@Test func aWordThatIsNeitherSaysWhy() throws {
    // No program by that name, and it was only a command because it isn't an expression.
    let shell = Shell()
    _ = try output("1...2...3", in: shell)
    #expect(shell.lastStatus.number != 0)
    // Quoted, or starting with a digit, a program still runs.
    #expect(try output(#""/bin/echo" quoted; ^echo plain"#) == "quoted\nplain\n")
}

@Test func anExpressionLongerThanTheStretchFirstReadEndsWhereSwiftEndsIt() throws {
    // The shell reads a little past each statement to find where it ends, and more when it has
    // not ended there.
    let terms = Array(repeating: "    + 1", count: 300).joined(separator: "\n")
    #expect(try output("0\n\(terms)\necho done\n") == "300\ndone\n")
}

@Test func whatATypeDeclaresIsNamedInItsExtensionsAsInItsBody() throws {
    // `x * 2` and `a() + x` are Swift, not a command `x` or `a`, in an extension of the type.
    let source = """
        struct P { var x: Int; func a() -> Int { x * 2 } }
        extension P { func b() -> Int { a() + x } }
        extension P { func c() -> Int { b() * x } }
        P(x: 2).c()
        """
    #expect(try output(source) == "12\n")
}

@Test func whatATypeAlreadyHasIsNamedInAnExtensionOfIt() throws {
    // Swift's types and protocols: `count - 1` is the property, though Array has `count(where:)`.
    let source = """
        extension Array { func last1() -> Int { count - 1 } }
        extension String { func shout() -> String { uppercased() + "!" } }
        extension Sequence { func size() -> Int { reduce(0) { total, _ in total + 1 } } }
        [1, 2, 3].last1()
        "hi".shout()
        [4, 5].size()
        """
    #expect(try output(source) == "2\n\"HI!\"\n2\n")

    // A type declared in an earlier entry.
    let shell = Shell()
    _ = try output("struct Q { var y: Int }", in: shell)
    #expect(
        try output("extension Q { func g() -> Int { y * 3 } }\nQ(y: 2).g()", in: shell) == "6\n"
    )
}

@Test func whatATypeInheritsOrConformsToIsNamedInItsBody() throws {
    // `x - a` is the superclass's property, not a command; `greet()` the protocol's.
    let source = """
        class P { var x = 1 }
        class Q: P { func f(_ a: Int) -> Int { x - a } }
        class R: Q { func g(_ a: Int) -> Int { x - a } }
        protocol Named { var name: String { get } }
        extension Named { func greet() -> String { "hi " + name } }
        struct S: Named { var name = "s"; func both() -> String { greet() } }
        Q().f(3)
        R().g(5)
        S().both()
        """
    #expect(try output(source) == "-2\n-4\n\"hi s\"\n")

    // A superclass declared in an earlier entry.
    let shell = Shell()
    _ = try output("class P { var x = 1 }", in: shell)
    #expect(
        try output("class Q: P { func h(_ a: Int) -> Int { x - a } }\nQ().h(4)", in: shell)
            == "-3\n"
    )
}
