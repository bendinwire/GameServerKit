import Foundation
import Vapor

/// Signing in with your name and birthday, for people who will never remember a secret word.
///
/// Joe's call (2026-12-26): alias + MM/DD gets a player back to their record on any device, and the
/// secret word stays as the backup. The birthday is stored on the person's word entries in the
/// shared list (`SecretWordEntry.birthday`), so it works in every game the word does and follows
/// renames and merges for free.
///
/// What it has to survive:
/// - Two people with the same name and birthday: nobody is picked, the player is told to use the
///   secret word.
/// - Renames: every name the record has used since the birthday was set keeps working
///   (`SecretWordEntry.aliases`), and the apps report a rename through `birthday/name`.
/// - Guessing: names are visible at the table and there are only 366 dates. Wrong guesses are
///   counted per name, whoever is asking, and a name locks for an hour after a few of them, so
///   walking the calendar takes days rather than minutes. A successful guess costs a stranger
///   at most someone's win rate; these are not bank accounts.
/// - Privacy: a birthday is only ever returned to the record's own devices, never in a room,
///   a leaderboard or an error message.
public enum BirthdaySignIn {
    /// "3/7", "03/07", "03-07", "0307" → "03-07". Nil for anything that isn't a real day
    /// (Feb 29 is real: someone was born on it).
    public static func parse(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(whereSeparator: { $0 == "/" || $0 == "-" || $0 == "." || $0 == " " })
        let month: Int?, day: Int?
        if parts.count == 2 {
            month = Int(parts[0]); day = Int(parts[1])
        } else if parts.count == 1, trimmed.count == 4, trimmed.allSatisfy(\.isNumber) {
            month = Int(trimmed.prefix(2)); day = Int(trimmed.suffix(2))
        } else {
            return nil
        }
        guard let month, let day, (1...12).contains(month) else { return nil }
        let daysIn = [31, 29, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month - 1]
        guard (1...daysIn).contains(day) else { return nil }
        return String(format: "%02d-%02d", month, day)
    }

    /// "03-07" → "03/07", the way people type it.
    public static func display(_ stored: String?) -> String? {
        stored.map { $0.replacingOccurrences(of: "-", with: "/") }
    }

    /// Case, spaces and punctuation don't matter: "Sorski!" and "sorski" are one name. Letters
    /// in any script and digits count; an emoji-only name has nothing to match on.
    public static func normalizeAlias(_ raw: String) -> String {
        String(raw.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    /// Matching entries grouped into people: entries that share an owner in any game are the
    /// same person (a merged record keeps every half's word).
    static func people(_ entries: [SecretWordEntry]) -> [[SecretWordEntry]] {
        var groups: [[SecretWordEntry]] = []
        for entry in entries {
            let owners = Set(entry.owners.map { "\($0.key):\($0.value)" })
            let touching = groups.indices.filter { i in
                groups[i].contains { !owners.isDisjoint(with: Set($0.owners.map { "\($0.key):\($0.value)" })) }
            }
            var merged = [entry]
            for i in touching.reversed() { merged += groups.remove(at: i) }
            groups.append(merged)
        }
        return groups
    }
}

/// Wrong birthday guesses per name, in memory (a restart forgets them, which costs nothing that
/// matters). Counted per name rather than per address, so a guesser can't spread the calendar
/// over many phones.
actor BirthdayGuessLimiter {
    static let shared = BirthdayGuessLimiter()
    static let allowedMisses = 5
    static let window: TimeInterval = 60 * 60

    private var misses: [String: [Date]] = [:]

    func isLocked(_ alias: String, now: Date = Date()) -> Bool {
        recent(alias, now: now).count >= Self.allowedMisses
    }

    func miss(_ alias: String, now: Date = Date()) {
        misses[alias] = recent(alias, now: now) + [now]
        if misses.count > 5000 { misses = misses.filter { !$0.value.isEmpty } }
    }

    func clear(_ alias: String) { misses[alias] = nil }

    private func recent(_ alias: String, now: Date) -> [Date] {
        (misses[alias] ?? []).filter { $0 > now.addingTimeInterval(-Self.window) }
    }
}

extension IdentityRoutes {
    public struct BirthdayRequest: Content {
        public let key: String
        /// "MM/DD"; empty clears it.
        public let birthday: String
        /// The name the player is using now, which becomes a name they can sign in with.
        public let name: String?
    }
    public struct BirthdayResponse: Content {
        /// "MM/DD", or nil once cleared.
        public let birthday: String?
        /// Someone else already signs in with this name and birthday, so neither of them can
        /// use it; the secret word still works. Says nothing about who.
        public let sharedWithAnother: Bool
    }
    public struct BirthdayNameRequest: Content { public let key: String; public let name: String }
    public struct BirthdayRedeemRequest: Content {
        public let key: String
        public let name: String
        public let birthday: String
    }

    /// Sets this person's birthday, creating their record (and word) if they have none yet.
    func setBirthday(req: Request) async throws -> BirthdayResponse {
        guard let words, let game else { throw Abort(.notFound) }
        try await WordAttemptLimiter.shared.allow(req, bucket: "birthday-set", perMinute: 20)
        let body = try req.content.decode(BirthdayRequest.self)
        let key = try requiredKey(body.key)
        let cleared = body.birthday.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let birthday = cleared ? nil : BirthdaySignIn.parse(body.birthday)
        if !cleared, birthday == nil {
            throw Abort(.badRequest, reason: "Type your birthday as MM/DD, like 03/07.")
        }
        let alias = body.name.map(BirthdaySignIn.normalizeAlias) ?? ""
        if birthday != nil, alias.isEmpty {
            throw Abort(.badRequest, reason: "Pick a name with some letters in it first.")
        }
        // The birthday rides on the word, so the record needs one; this mints it if not.
        _ = await identities.permanentCode(for: key, avoiding: await words.allWords())
        guard let identity = await identities.identity(for: key) else { throw Abort(.internalServerError) }
        _ = await syncedCode(identity)
        guard await words.setBirthday(birthday, alias: alias, game: game, identity: identity.id) else {
            throw Abort(.internalServerError, reason: "Couldn't save your birthday. Try again.")
        }
        var shared = false
        if let birthday {
            shared = BirthdaySignIn.people(await words.birthdayMatches(alias: alias, birthday: birthday)).count > 1
        }
        return BirthdayResponse(birthday: BirthdaySignIn.display(birthday), sharedWithAnother: shared)
    }

    /// The player renamed themselves: the new name signs in with the birthday too.
    func noteBirthdayName(req: Request) async throws -> HTTPStatus {
        guard let words, let game else { throw Abort(.notFound) }
        let body = try req.content.decode(BirthdayNameRequest.self)
        let key = try requiredKey(body.key)
        let alias = BirthdaySignIn.normalizeAlias(body.name)
        guard !alias.isEmpty, let identity = await identities.identity(for: key) else { return .noContent }
        await words.addAlias(alias, game: game, identity: identity.id)
        return .noContent
    }

    /// Name + birthday → this device joins that person's record, exactly as typing their word
    /// would. 404 for no match, 409 when two people share the name and birthday, 429 when the
    /// name has had too many wrong guesses. The messages never confirm a name exists.
    func redeemBirthday(req: Request) async throws -> RedeemResponse {
        guard let words, let game else { throw Abort(.notFound) }
        try await WordAttemptLimiter.shared.allow(req, bucket: "birthday-redeem", perMinute: 10)
        let body = try req.content.decode(BirthdayRedeemRequest.self)
        let key = try requiredKey(body.key)
        let alias = BirthdaySignIn.normalizeAlias(body.name)
        guard let birthday = BirthdaySignIn.parse(body.birthday) else {
            throw Abort(.badRequest, reason: "Type your birthday as MM/DD, like 03/07.")
        }
        guard !alias.isEmpty else { throw Abort(.notFound, reason: Self.noMatch) }
        if await BirthdayGuessLimiter.shared.isLocked(alias) {
            throw Abort(.tooManyRequests, reason: "Too many tries for that name. Use your secret word, or try again in an hour.")
        }
        let people = BirthdaySignIn.people(await words.birthdayMatches(alias: alias, birthday: birthday))
        guard let person = people.first else {
            await BirthdayGuessLimiter.shared.miss(alias)
            throw Abort(.notFound, reason: Self.noMatch)
        }
        guard people.count == 1 else {
            throw Abort(.conflict, reason: "More than one player has that name and birthday. Use your secret word instead.")
        }
        await BirthdayGuessLimiter.shared.clear(alias)
        // Already this person on this device: nothing to join.
        if let mine = await identities.identity(for: key), person.contains(where: { $0.owners[game] == mine.id }) {
            return RedeemResponse(devices: mine.keys.count, alreadyLinked: true)
        }
        // The word that opens this person's record HERE: one this game already files under them,
        // else one that can be carried over from the other game.
        var word: String?
        if let id = person.lazy.compactMap({ $0.owners[game] }).first,
           let identity = await identities.identity(withId: id), !identity.keys.isEmpty {
            word = await syncedCode(identity)
        }
        word = word ?? person.first { $0.localOnly != true }?.word
        guard let word else {
            throw Abort(.conflict, reason: "Use your secret word the first time in this game.")
        }
        return try await redeem(code: word, key: key)
    }

    public struct BirthdayNameCheck: Content {
        /// Someone signs in with this name and a birthday, so the sign-in sheet can hide the
        /// secret word field. Says nothing about whose record or which birthday.
        public let hasBirthday: Bool
    }

    /// Asked while the name is typed in the sign-in sheet.
    func nameHasBirthday(req: Request) async throws -> BirthdayNameCheck {
        guard let words else { throw Abort(.notFound) }
        try await WordAttemptLimiter.shared.allow(req, bucket: "birthday-name", perMinute: 60)
        let alias = BirthdaySignIn.normalizeAlias((try? req.query.get(String.self, at: "name")) ?? "")
        return BirthdayNameCheck(hasBirthday: await words.aliasHasBirthday(alias))
    }

    static let noMatch = "That name and birthday don't match anyone. Check both, or use your secret word."
}
