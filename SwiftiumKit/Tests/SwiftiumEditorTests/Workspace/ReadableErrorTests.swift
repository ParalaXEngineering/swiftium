import SwiftiumEditor
import Testing

@Test func readableErrorExtractsTheReason() {
    #expect(readableError(#"refused(reason: "a \"b\"")"#) == #"a "b""#)
    #expect(readableError(#"invalidArgument("bad")"#) == "bad")
    #expect(readableError("plain text") == "plain text")
}
