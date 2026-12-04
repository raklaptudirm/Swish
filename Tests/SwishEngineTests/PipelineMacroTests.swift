import Swiit
import Testing

@testable import SwishEngine

// `#pipeline`: each stage decided as the program is checked, from the type of what flows into it
// (Docs/Design/typed-stages.md). Written here by hand, as the front end writes it.

private func output(_ source: String, in shell: Shell = Shell()) throws -> String {
    try onLargeStack { try shell.runner.capturing { shell.enter(source) } }
}

/// The type error that stops `source` before it runs, or nil.
private func checkError(_ source: String) -> String? {
    switch Shell().prepare(source) {
    case .success: return nil
    case .failure(let diagnostic): return diagnostic.message
    }
}

@Test func aStageIsAMemberOfWhatFlowsIn() throws {
    let records = #"let xs = [(n: 2, s: "b"), (n: 1, s: "a"), (n: 3, s: "c")]; "#
    // The one value's own, the items as they come, the items collected, each item's.
    #expect(try output(#"#pipeline(from: "ab", stage: "count").run()"#) == "2\n")
    #expect(
        try output(
            records + #"#pipeline(from: xs, stage: "sorted", "--by", "n", stage: "get", "s").run()"#
        )
            == "a\nb\nc\n"
    )
    #expect(
        try output(#"#pipeline(from: ["abc", "de"], stage: "uppercased").run()"#) == "ABC\nDE\n"
    )
    #expect(
        try output(
            #"#pipeline(from: [3, 1, 2], stage: "sorted", stage: "prefix", "2", stage: "map", { $0 * 10 }).run()"#
        ) == "10\n20\n"
    )
}

@Test func aStagesClosureKnowsItsParameter() {
    // `$0` is what the stage before gives: an Int has no uppercased().
    #expect(
        checkError(#"#pipeline(from: [1, 2], stage: "map", { $0.uppercased() }).run()"#) != nil
    )
    #expect(
        checkError(#"#pipeline(from: ["a"], stage: "map", { $0.uppercased() }).run()"#) == nil
    )
}

@Test func aFunctionStageTakesTheItemsAsItsInputSays() throws {
    let functions = """
        func double(@input _ n: Int) -> Int { n * 2 }
        func total(@input _ xs: [Int]) -> Int { xs.reduce(0, +) }
        var calls = 0
        func count() -> Int { calls }

        """
    // A program's lines are text, converted as words are.
    #expect(
        try output(functions + #"#pipeline(stage: "seq", "3", stage: "double").run()"#)
            == "2\n4\n6\n"
    )
    #expect(
        try output(
            functions + #"#pipeline(stage: "seq", "4", stage: "double", stage: "total").run()"#
        )
            == "20\n"
    )
    #expect(try output(functions + #"#pipeline(from: [5], stage: "double").run()"#) == "10\n")
}

@Test func programsAreAroundTheSwiftStages() throws {
    #expect(
        try output(
            #"#pipeline(stage: "printf", "b\na\n", stage: "sorted", stage: "tr", "a-z", "A-Z").run()"#
        ) == "A\nB\n"
    )
    // A program before nothing Swift is a pipeline of programs.
    #expect(try output(#"#pipeline(stage: "printf", "x\n", stage: "tr", "x", "y").run()"#) == "y\n")
    #expect(
        checkError(
            #"#pipeline(from: [1], stage: "map", { $0 }, stage: "cat", stage: "sorted").run()"#
        )
            == "sorted: a pipeline can only have one run of Swift stages for now"
    )
}

@Test func wordsAFunctionDoesNotTakeStopTheProgramBeforeItRuns() {
    let functions = """
        func f(_ n: Int, verbose: Bool = false) {}
        func double(@input _ n: Int) -> Int { n * 2 }

        """
    // Checked whole, so `print` never runs, first stage or piped.
    #expect(
        checkError(functions + #"print(1); #pipeline(stage: "f", "1", "--bogus").run()"#)
            == "f: unknown option --bogus"
    )
    #expect(
        checkError(functions + #"#pipeline(stage: "f", "x").run()"#)?.hasPrefix("f: ") == true
    )
    #expect(
        checkError(functions + #"#pipeline(from: [1], stage: "double", "2").run()"#)
            == "double: unexpected argument '2'"
    )
}
