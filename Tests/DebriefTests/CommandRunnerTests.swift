import Foundation
import Testing
@testable import Debrief

struct CommandRunnerTests {
    @Test func earlyClosedInputDoesNotTerminateOrHangTheParent() async throws {
        let result = try await CommandRunner.run("/bin/sh", ["-c", "exec 0<&-; /bin/sleep 0.05; printf done"], input: Data(repeating: 65, count: 1024 * 1024))
        #expect(result.status == 0 && result.text == "done")
    }

    @Test func streamedInputStillArrivesIntact() async throws {
        let data = Data(repeating: 65, count: 128 * 1024)
        let result = try await CommandRunner.run("/bin/cat", [], input: data)
        #expect(result.status == 0 && result.data == data)
    }
}
