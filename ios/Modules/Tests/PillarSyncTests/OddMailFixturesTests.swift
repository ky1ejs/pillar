import Testing
@testable import PillarSync

struct OddMailFixturesTests {
    /// The fixtures are text in Swift files, which the compiler takes whether or not it is JSON, and `FakeGmailServer`
    /// answers a 404 for one it can't read. So each one parses here, as the mail its number names.
    @Test(arguments: OddMail.fixtures)
    func everyFixtureIsTheMailItsNumberNames(fixture: OddMail.Fixture) throws {
        let message = try OddMail.message(fixture)
        #expect(message["id"] as? String == fixture.messageID)
        #expect(message["threadId"] as? String == fixture.threadID)
        #expect(message["payload"] is [String: Any])
    }
}
