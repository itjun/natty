import Foundation

@main
enum CommandFinishedPolicyTests {
    static func main() {
        fallback()
        failures()
        print("ok")
    }

    static func fallback() {
        let policy = CommandFinishedPolicy.fallback
        expect(policy.actions(exitCode: 0, duration: 12, attended: false) == (true, false), "long command in a hidden session notifies")
        expect(policy.actions(exitCode: 0, duration: 12, attended: true) == (false, false), "the user is looking at it")
        expect(policy.actions(exitCode: 0, duration: 9, attended: false) == (false, false), "short commands stay quiet")
        expect(policy.actions(exitCode: nil, duration: 0, attended: false) == (false, false), "unknown status is not a failure")
    }

    static func failures() {
        for attended in [false, true] {
            for duration in [0.01, 51.3] {
                for exitCode in [1, 2, 126, 127, 130] {
                    expect(CommandFinishedPolicy.fallback.actions(exitCode: exitCode, duration: duration, attended: attended) == (true, false),
                           "every failure notifies regardless of duration or visibility")
                }
            }
        }
    }

    static func expect(_ condition: Bool, _ message: String) {
        if !condition { fail(message) }
    }

    static func fail(_ message: String) -> Never {
        fputs("FAIL \(message)\n", stderr)
        exit(1)
    }
}
