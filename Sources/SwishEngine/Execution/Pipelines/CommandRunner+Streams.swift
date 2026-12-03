import Foundation
import Swiit
import SwishLibrary

/// Items read one at a time, as the stages of a pipeline pass them on.
final class ValueStream: @unchecked Sendable {  // safe: a stream is read by one stage at a time
    private let pull: () throws -> Value?

    init(_ pull: @escaping () throws -> Value?) {
        self.pull = pull
    }

    func next() throws -> Value? { try pull() }

    static var empty: ValueStream { ValueStream { nil } }

    /// Lines of an external program's output, read as they arrive.
    /// Reading waits through the interpreter, so other tasks run meanwhile.
    static func lines(from fd: Int32) -> ValueStream {
        let reader = LineReader(fd: fd)
        return ValueStream { reader.next().map { Value($0) } }
    }
}

/// Reads a descriptor a line at a time, keeping what it has read past the line for the next.

private final class LineReader {
    private let fd: Int32
    private var buffer: [UInt8] = []
    private var start = 0
    private var atEnd = false

    init(fd: Int32) {
        self.fd = fd
    }

    func next() -> String? {
        while true {
            if let newline = buffer[start...].firstIndex(of: UInt8(ascii: "\n")) {
                var line = buffer[start..<newline]
                if line.last == UInt8(ascii: "\r") { line = line.dropLast() }
                start = newline + 1
                return String(decoding: line, as: UTF8.self)
            }
            if atEnd {
                guard start < buffer.count else { return nil }
                defer { start = buffer.count }
                return String(decoding: buffer[start...], as: UTF8.self)
            }
            buffer.removeSubrange(..<start)
            start = 0
            var chunk = [UInt8](repeating: 0, count: 64 * 1024)
            let count = Interpreter.whileWaiting { read(fd, &chunk, chunk.count) }
            if count > 0 {
                buffer += chunk[..<count]
            } else if !(count == -1 && errno == EINTR) {
                atEnd = true
            }
        }
    }
}

/// Writing into a pipe whose reader has gone, as in `… | head -1`.
private struct BrokenPipe: Error {}

extension CommandRunner {
    /// Runs the in-process run of a pipeline: reads `input` (an external
    /// stage's output, or -1 when the run starts the pipeline), and writes
    /// its items as text to `output`, one per line.
    func runSegment(
        _ stages: ArraySlice<Stage>,
        input: Int32,
        output: Int32,
        toExternal: Bool
    ) throws {
        // Text the functions' own commands print goes to the same place.
        let savedOutput = stdoutFD
        stdoutFD = output
        defer { stdoutFD = savedOutput }

        var stream: ValueStream? = input >= 0 ? .lines(from: input) : nil
        var upstreamIsExternal = input >= 0
        for stage in stages {
            switch stage {
            case .segment(let stages, _, _):
                // The lines of the programs before it, or none.
                let lines = stream ?? .empty
                let input = preludeTypes.stream(readsProgram: upstreamIsExternal) {
                    try lines.next()
                }
                stream = self.elements(of: try interpreter.call(stages, with: [input]))
            case .value(let value):
                stream = self.elements(of: value)
            case .external:
                preconditionFailure("a program runs in a process of its own")
            }
            upstreamIsExternal = false
        }

        guard let stream else { return }
        try display(stream, to: output, toExternal: toExternal)
    }

    /// A value's items, shown as the end of a pipeline shows them.
    func displayItems(_ value: Value) throws {
        try display(self.elements(of: value), to: stdoutFD, toExternal: false)
    }

    /// Writes items as text: for a person, formatted, or for a program, as rows.
    private func display(_ items: ValueStream, to output: Int32, toExternal: Bool) throws {
        // An item that wraps a value (parsed JSON) shows as the value.
        let stream = ValueStream { try items.next().map(self.unwrapped) }
        do {
            if toExternal {
                // Records as the rows they'd display as, so `ls | grep x` works.
                let formatter = DisplayFormatter.forProgram(
                    fd: output,
                    registry: services.displayRegistry
                )
                while let item = try stream.next() {
                    if item.kind == .function {
                        throw RuntimeError("can't send a function to an external command")
                    }
                    guard formatter.add(item) else { throw BrokenPipe() }
                }
                guard formatter.finish() else { throw BrokenPipe() }
            } else {
                // The end of the pipeline: format for a person.
                let formatter = DisplayFormatter(fd: output, registry: services.displayRegistry)
                while let item = try stream.next() {
                    guard formatter.add(item) else { throw BrokenPipe() }
                }
                formatter.finish()
            }
        } catch is BrokenPipe {
            // The reader has what it wanted; stop producing.
        }
    }
}

extension CommandRunner {
    /// What a value that stands for another (a `Wrapping` one, like parsed JSON) is where it flows
    /// and where it is shown.
    func unwrapped(_ value: Value) -> Value {
        var value = value
        while value.kind == .structure,
            interpreter.typeExpression(of: value)
                .conforms(to: preludeTypes.wrapping, in: interpreter),
            let inner = try? interpreter.value(forMember: "wrapped", of: value)
        {
            value = inner
        }
        return value
    }

    /// A list flows as its elements, as does a Swift sequence (a Set, a range of Ints, a command's
    /// output, a stream); nothing as no items, anything else as a single item. What a value wraps
    /// is what flows.
    func elements(of wrapped: Value) -> ValueStream {
        let value = unwrapped(wrapped)
        if value.kind == .nothing { return .empty }
        if let read = preludeTypes.reader(of: value) { return ValueStream(read) }
        var pending: Value? = value
        return ValueStream {
            defer { pending = nil }
            return pending
        }
    }
}
