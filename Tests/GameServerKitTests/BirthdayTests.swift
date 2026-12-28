import Foundation
import Testing
import Vapor
import XCTVapor
@testable import GameServerKit

private func scratch(_ name: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("gsk-bday-\(name)-\(UUID().uuidString).json")
}

private struct Game {
    let app: Application
    let identities: PlayerIdentityStore
}

private func makeGame(_ name: String, words: URL) async throws -> Game {
    let app = try await Application.make(.testing)
    let identities = PlayerIdentityStore(fileURL: scratch("\(name)-ids"))
    try app.register(collection: IdentityRoutes(identities: identities, linkCodes: LinkCodeStore(),
                                                words: SecretWordRegistry(fileURL: words), game: name) { _ in 0 })
    return Game(app: app, identities: identities)
}

private struct Status: Codable { let devices: Int; let keys: [String]; let code: String?; let birthday: String? }
private struct BirthdayAnswer: Codable { let birthday: String?; let sharedWithAnother: Bool }
private struct Redeemed: Codable { let devices: Int; let alreadyLinked: Bool }

@discardableResult
private func post(_ game: Game, _ path: String, _ body: [String: String], ip: String = UUID().uuidString) async throws -> (HTTPStatus, ByteBuffer) {
    var out: (HTTPStatus, ByteBuffer) = (.internalServerError, ByteBuffer())
    try await game.app.test(.POST, path, beforeRequest: { req async throws in
        req.headers.replaceOrAdd(name: "X-Forwarded-For", value: ip)
        try req.content.encode(body)
    }) { res async throws in out = (res.status, res.body) }
    return out
}

@Test func birthdaysParseTheWaysPeopleTypeThem() {
    #expect(BirthdaySignIn.parse("3/7") == "03-07")
    #expect(BirthdaySignIn.parse(" 03/07 ") == "03-07")
    #expect(BirthdaySignIn.parse("12-25") == "12-25")
    #expect(BirthdaySignIn.parse("0229") == "02-29")
    #expect(BirthdaySignIn.parse("02/30") == nil)
    #expect(BirthdaySignIn.parse("13/01") == nil)
    #expect(BirthdaySignIn.parse("03/07/1980") == nil)
    #expect(BirthdaySignIn.parse("march 7") == nil)
    #expect(BirthdaySignIn.normalizeAlias("Sorski!") == "sorski")
    #expect(BirthdaySignIn.normalizeAlias("Olive The Great!!!!!") == "olivethegreat")
    #expect(BirthdaySignIn.normalizeAlias("😀") == "")
}

@Test func nameAndBirthdayGetYouBackInBothGames() async throws {
    let words = scratch("shared")
    let swoop = try await makeGame("swoop", words: words)
    let qf = try await makeGame("quadfecta", words: words)
    defer { Task { try? await swoop.app.asyncShutdown(); try? await qf.app.asyncShutdown() } }

    // A Swoop player who never opened the word screen: no record yet. Setting a birthday makes one.
    let (setStatus, setBody) = try await post(swoop, "api/v1/birthday", ["key": "bambi-ipad", "birthday": "4/9", "name": "Bambi"])
    #expect(setStatus == .ok)
    #expect(try JSONDecoder().decode(BirthdayAnswer.self, from: setBody) .birthday == "04/09")
    let record = await swoop.identities.identity(for: "bambi-ipad")!.id
    try await swoop.app.test(.GET, "api/v1/link?key=bambi-ipad") { res async throws in
        #expect(try res.content.decode(Status.self).birthday == "04/09")
    }
    // A stranger's status never carries it.
    try await swoop.app.test(.GET, "api/v1/link?key=stranger") { res async throws in
        #expect(try res.content.decode(Status.self).birthday == nil)
    }

    // A new phone: name (any case or punctuation) plus birthday joins the record.
    #expect(try await post(swoop, "api/v1/birthday/redeem", ["key": "bambi-phone", "name": "bambi!", "birthday": "04/09"]).0 == .ok)
    #expect(await swoop.identities.identity(for: "bambi-phone")?.id == record)
    // Asking again from the same device is not an error.
    let (againStatus, againBody) = try await post(swoop, "api/v1/birthday/redeem", ["key": "bambi-phone", "name": "Bambi", "birthday": "4/9"])
    #expect(againStatus == .ok)
    #expect(try JSONDecoder().decode(Redeemed.self, from: againBody).alreadyLinked)

    // Wrong day, wrong name.
    #expect(try await post(swoop, "api/v1/birthday/redeem", ["key": "wrong-day-key", "name": "Bambi", "birthday": "04/10"]).0 == .notFound)
    #expect(try await post(swoop, "api/v1/birthday/redeem", ["key": "wrong-name-key", "name": "Bambo", "birthday": "04/09"]).0 == .notFound)

    // Quadfecta: the same name and birthday start her Quadfecta record from the shared word.
    #expect(try await post(qf, "api/v1/birthday/redeem", ["key": "bambi-qf", "name": "Bambi", "birthday": "04/09"]).0 == .ok)
    let qfCode = await qf.identities.identity(for: "bambi-qf")?.linkCode
    #expect(qfCode == (await swoop.identities.identity(for: "bambi-ipad")?.linkCode))

    // A rename keeps the old name working and adds the new one.
    #expect(try await post(swoop, "api/v1/birthday/name", ["key": "bambi-ipad", "name": "Bambi Bee"]).0 == .noContent)
    #expect(try await post(swoop, "api/v1/birthday/redeem", ["key": "bambi-mac", "name": "Bambi Bee", "birthday": "04/09"]).0 == .ok)
    #expect(try await post(swoop, "api/v1/birthday/redeem", ["key": "bambi-tv", "name": "Bambi", "birthday": "04/09"]).0 == .ok)
    #expect(Set(await swoop.identities.keys(sameAs: "bambi-tv")) == ["bambi-ipad", "bambi-phone", "bambi-mac", "bambi-tv"])

    // A new secret word keeps the birthday.
    #expect(try await post(swoop, "api/v1/word", ["key": "bambi-ipad", "word": "FAWNS1"]).0 == .ok)
    #expect(try await post(swoop, "api/v1/birthday/redeem", ["key": "bambi-pc", "name": "Bambi", "birthday": "04/09"]).0 == .ok)
    #expect(await swoop.identities.identity(for: "bambi-pc")?.id == record)

    // Clearing it stops it working.
    #expect(try await post(swoop, "api/v1/birthday", ["key": "bambi-ipad", "birthday": ""]).0 == .ok)
    #expect(try await post(swoop, "api/v1/birthday/redeem", ["key": "bambi-web", "name": "Bambi", "birthday": "04/09"]).0 == .notFound)
}

@Test func twoPeopleWithTheSameNameAndBirthdayGetTheWordInstead() async throws {
    let swoop = try await makeGame("swoop", words: scratch("shared"))
    defer { Task { try? await swoop.app.asyncShutdown() } }
    try await post(swoop, "api/v1/birthday", ["key": "dave-one-key", "birthday": "07/04", "name": "Dave"])
    let (_, body) = try await post(swoop, "api/v1/birthday", ["key": "dave-two-key", "birthday": "07/04", "name": "dave"])
    #expect(try JSONDecoder().decode(BirthdayAnswer.self, from: body).sharedWithAnother)
    #expect(try await post(swoop, "api/v1/birthday/redeem", ["key": "dave-new", "name": "Dave", "birthday": "07/04"]).0 == .conflict)
    #expect(await swoop.identities.identity(for: "dave-new") == nil)
}

@Test func guessingANamesBirthdayLocksTheName() async throws {
    let swoop = try await makeGame("swoop", words: scratch("shared"))
    defer { Task { try? await swoop.app.asyncShutdown() } }
    try await post(swoop, "api/v1/birthday", ["key": "kenzie-1", "birthday": "11/30", "name": "Kenzie"])
    // Spread over many addresses, so only the per-name count can stop it.
    for day in 1...BirthdayGuessLimiter.allowedMisses {
        let status = try await post(swoop, "api/v1/birthday/redeem",
                                    ["key": "guesser-\(day)", "name": "Kenzie", "birthday": "01/\(day)"], ip: "10.1.0.\(day)").0
        #expect(status == .notFound)
    }
    #expect(try await post(swoop, "api/v1/birthday/redeem", ["key": "guesser-x", "name": "Kenzie", "birthday": "11/30"], ip: "10.2.0.1").0 == .tooManyRequests)
    await BirthdayGuessLimiter.shared.clear("kenzie")
}

@Test func mergedRecordsAreOnePersonNotTwo() {
    let a = UUID(), b = UUID()
    let one = SecretWordEntry(word: "AMBER8", owners: ["swoop": a], updatedAt: "", birthday: "01-02", aliases: ["mag"])
    let two = SecretWordEntry(word: "QUARTZ", owners: ["swoop": a, "quadfecta": b], updatedAt: "", birthday: "01-02", aliases: ["mag"])
    let other = SecretWordEntry(word: "TIGER4", owners: ["swoop": UUID()], updatedAt: "", birthday: "01-02", aliases: ["mag"])
    #expect(BirthdaySignIn.people([one, two]).count == 1)
    #expect(BirthdaySignIn.people([one, other, two]).count == 2)
}

/// The sign-in sheet hides the secret word for a name that signs in with a birthday, and a
/// brand-new name + birthday becomes a new player (a fresh key, then birthday) on no match.
@Test func nameCheckAndANewPlayerByBirthday() async throws {
    let words = scratch("shared-new")
    let swoop = try await makeGame("swoop", words: words)
    let qf = try await makeGame("quadfecta", words: words)
    defer { Task { try? await swoop.app.asyncShutdown(); try? await qf.app.asyncShutdown() } }
    struct Check: Codable { let hasBirthday: Bool }
    func check(_ game: Game, _ name: String) async throws -> Bool {
        var out = false
        try await game.app.test(.GET, "api/v1/birthday/name?name=\(name)", beforeRequest: { req async throws in
            req.headers.replaceOrAdd(name: "X-Forwarded-For", value: UUID().uuidString)
        }) { res async throws in out = try res.content.decode(Check.self).hasBirthday }
        return out
    }
    #expect(try await check(swoop, "Gwen") == false)
    // Gwen is new: no match, so the sheet starts her as a new player with that birthday.
    #expect(try await post(swoop, "api/v1/birthday/redeem", ["key": "gwen-mac", "name": "Gwen", "birthday": "05/30"]).0 == .notFound)
    #expect(try await post(swoop, "api/v1/birthday", ["key": "gwen-mac", "name": "Gwen", "birthday": "05/30"]).0 == .ok)
    #expect(try await check(swoop, "gwen!") == true)
    // And in the other game.
    #expect(try await check(qf, "Gwen") == true)
    #expect(try await post(qf, "api/v1/birthday/redeem", ["key": "gwen-ipad", "name": "Gwen", "birthday": "5/30"]).0 == .ok)
}
