import Foundation

// Test runner: `make test`. Exits 0 when every check passed, 1 otherwise.

setvbuf(stdout, nil, _IOLBF, 0)

let scratch = try Scratch()
do {
    try runUnitTests(scratch: scratch)
    try await runLifecycleTests(scratch: scratch)
} catch {
    Check.that(false, "a test threw: \(error)")
}
scratch.remove()

print(Check.failures == 0 ? "ok: \(Check.checks) checks passed" : "FAILED: \(Check.failures) of \(Check.checks) checks failed")
exit(Check.failures == 0 ? 0 : 1)
