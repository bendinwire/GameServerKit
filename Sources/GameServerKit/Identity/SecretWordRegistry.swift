import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// One secret word, and the record it unlocks in each game.
///
/// A person's word is the same in every game they play, but their device keys are not (each game
/// stores its own key) and neither are their identity records (each server keeps its own file).
/// So the word is the one thing that ties the games together: it names this person's identity in
/// Swoop AND in Quadfecta, and typing it in either game joins that game's record.
public struct SecretWordEntry: Codable, Equatable, Sendable {
    /// Uppercased, letters and digits only.
    public var word: String
    /// Game name ("swoop", "quadfecta") to that game's `PlayerIdentity.id`.
    public var owners: [String: UUID]
    /// Set when two games each handed out the same random word to two different people before
    /// the games shared a list. Each keeps working in its own game, but neither can be carried to
    /// the other game: there is no telling which of the two people typed it. Optional so an
    /// entry written without it decodes.
    public var localOnly: Bool?
    public var updatedAt: String
    /// The person's birthday as "MM-DD" (no year), for signing in with name + birthday. Kept on
    /// the word's entry so it follows the person everywhere the word does: both games, a renamed
    /// word, a merge. Never sent to anyone but the record's own devices. Optional so an entry
    /// written without it decodes.
    public var birthday: String?
    /// Every name (normalized, see `BirthdaySignIn.normalizeAlias`) this person has played
    /// under since setting a birthday, oldest first. Any of them works with the birthday, so a
    /// rename does not lock anyone out.
    public var aliases: [String]?

    public init(word: String, owners: [String: UUID], localOnly: Bool? = nil, updatedAt: String,
                birthday: String? = nil, aliases: [String]? = nil) {
        self.word = word
        self.owners = owners
        self.localOnly = localOnly
        self.updatedAt = updatedAt
        self.birthday = birthday
        self.aliases = aliases
    }
}

/// What a typed word may look like when a player picks their own. Random words the server hands
/// out (BARREL, TIGER4) predate these rules and are not held to them.
public struct SecretWordRules: Sendable {
    public var minLength: Int
    public var maxLength: Int
    /// Off by Joe's call (2026-11-17): any word of six or more, like BANANAS. Turning it on
    /// would make a dictionary word a stranger might try (PIZZAS) into one they won't (PIZZA42).
    public var requireDigit: Bool

    public init(minLength: Int = 6, maxLength: Int = 20, requireDigit: Bool = false) {
        self.minLength = minLength
        self.maxLength = maxLength
        self.requireDigit = requireDigit
    }

    public static let standard = SecretWordRules()

    public enum Problem: String, Codable, Sendable {
        case tooShort, tooLong, badCharacters, needsDigit, needsLetter, notAllowed
    }

    /// Uppercased with surrounding space gone, so "maple7 " and "MAPLE7" are one word.
    public static func normalize(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }

    /// Nil when a normalized word is fit to claim.
    public func problem(with word: String) -> Problem? {
        guard word.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return .badCharacters }
        if word.count < minLength { return .tooShort }
        if word.count > maxLength { return .tooLong }
        if !word.contains(where: \.isLetter) { return .needsLetter }
        if requireDigit, !word.contains(where: \.isNumber) { return .needsDigit }
        // Nobody else ever sees it, but it is on the person's own screen and in support emails.
        if !NameFilter.isClean(word) { return .notAllowed }
        return nil
    }

    public func message(for problem: Problem) -> String {
        switch problem {
        case .tooShort: return "Use at least \(minLength) letters."
        case .tooLong: return "Keep it to \(maxLength) characters or fewer."
        case .badCharacters: return "Letters and numbers only."
        case .needsDigit: return "Add at least one number, like MAPLE7."
        case .needsLetter: return "Use some letters too."
        case .notAllowed: return "Pick a different word."
        }
    }
}

/// The list of secret words shared by every game on this machine.
///
/// A plain JSON file both servers read and write, locked with flock(2) for each change. No cache:
/// the other game may have written since we last looked, and the file is a few kilobytes.
/// Swoop and Quadfecta run as two processes on the same host, so a file is all the "shared
/// service" this needs.
public actor SecretWordRegistry {
    public let url: URL
    private let lockURL: URL

    /// `SECRET_WORDS_FILE` wins, so a test or a second host can point elsewhere. Production uses
    /// one folder outside either app's own so neither deploy owns it; a dev machine without that
    /// folder gets a file in the working directory (one game only, which is all it runs).
    public static func defaultURL() -> URL {
        if let path = ProcessInfo.processInfo.environment["SECRET_WORDS_FILE"], !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: sharedFolder, isDirectory: &isDirectory), isDirectory.boolValue {
            return URL(fileURLWithPath: sharedFolder).appendingPathComponent("secret_words.json")
        }
        return URL(fileURLWithPath: "secret_words.json")
    }

    public static let sharedFolder = "/opt/flexgames-shared"

    public init(fileURL: URL = SecretWordRegistry.defaultURL()) {
        self.url = fileURL
        self.lockURL = fileURL.appendingPathExtension("lock")
    }

    // MARK: Reads

    public func entry(word: String) -> SecretWordEntry? {
        read().first { $0.word == word }
    }

    /// The entry that names this game's identity, if it has one. A merged record can be named by
    /// more than one word (see `transfer`); `preferring` picks the one the record shows, its own
    /// `linkCode`, when that is among them.
    public func entry(game: String, identity: UUID, preferring word: String? = nil) -> SecretWordEntry? {
        let mine = read().filter { $0.owners[game] == identity }
        return mine.first { $0.word == word } ?? mine.first
    }

    public func allWords() -> Set<String> {
        Set(read().map(\.word))
    }

    // MARK: Writes

    /// Brings a game's existing words into the shared list: run once at startup. Idempotent.
    /// A word another game already holds for an identity this game cannot vouch for becomes
    /// `localOnly`: both holders keep it in their own game, neither can carry it across.
    public func importLocal(game: String, codes: [(identity: UUID, word: String)]) {
        mutate { entries in
            for (identity, word) in codes {
                // Already the word this identity is filed under: nothing to do.
                if entries.contains(where: { $0.word == word && $0.owners[game] == identity }) { continue }
                // This identity is filed under another word already (a word chosen in this game
                // or the other one, which this game's own copy hasn't caught up with). The shared
                // list wins; the caller syncs the local copy from it.
                if entries.contains(where: { $0.owners[game] == identity }) { continue }
                if let i = entries.firstIndex(where: { $0.word == word }) {
                    if entries[i].owners[game] == nil {
                        entries[i].owners[game] = identity
                        entries[i].localOnly = true
                        entries[i].updatedAt = Self.now()
                    }
                    // A different identity of THIS game under the same word cannot happen (the
                    // local store keeps them unique); ignore rather than guess.
                } else {
                    entries.append(SecretWordEntry(word: word, owners: [game: identity], updatedAt: Self.now()))
                }
            }
        }
    }

    public enum ClaimOutcome: Equatable, Sendable {
        case claimed(SecretWordEntry)
        /// Someone else holds it, in this game or another one.
        case taken
    }

    /// Makes `word` this person's word. If they already have one, it is renamed in place, so the
    /// record it names in every OTHER game moves to the new word too and the old word stops
    /// working everywhere at once.
    public func claim(_ word: String, game: String, identity: UUID) -> ClaimOutcome {
        var outcome = ClaimOutcome.taken
        mutate { entries in
            // Whatever birthday this record had rides along to the new word.
            let carried = entries.first { $0.owners[game] == identity && $0.birthday != nil }
            defer {
                if case .claimed(let claimed) = outcome, let carried,
                   let i = entries.firstIndex(where: { $0.word == claimed.word }), entries[i].birthday == nil {
                    entries[i].birthday = carried.birthday
                    entries[i].aliases = carried.aliases
                    outcome = .claimed(entries[i])
                }
            }
            let mine = entries.firstIndex { $0.owners[game] == identity }
            if let holder = entries.firstIndex(where: { $0.word == word }) {
                guard holder == mine else { return }
                outcome = .claimed(entries[holder])
                return
            }
            if let mine {
                if entries[mine].localOnly == true {
                    // The old word was shared by accident with a stranger in another game; the
                    // stranger keeps it, and this person leaves with a word of their own.
                    entries[mine].owners[game] = nil
                    if entries[mine].owners.isEmpty { entries.remove(at: mine) }
                    let fresh = SecretWordEntry(word: word, owners: [game: identity], updatedAt: Self.now())
                    entries.append(fresh)
                    outcome = .claimed(fresh)
                } else {
                    entries[mine].word = word
                    entries[mine].updatedAt = Self.now()
                    outcome = .claimed(entries[mine])
                }
                // Any other word this record carried in from a merge goes too: picking a new
                // word means the old ones stop working.
                for i in entries.indices.reversed() where entries[i].word != word && entries[i].owners[game] == identity {
                    entries[i].owners[game] = nil
                    if entries[i].owners.isEmpty { entries.remove(at: i) }
                }
            } else {
                let fresh = SecretWordEntry(word: word, owners: [game: identity], updatedAt: Self.now())
                entries.append(fresh)
                outcome = .claimed(fresh)
            }
        }
        return outcome
    }

    /// Files this game's `identity` under a word another game already owns: the person typed
    /// their word into a game they have not used it in yet. Any word this identity had in this
    /// game is given up, unless `exclusive` is false (a merge, where the record keeps every word
    /// that named either half). Nil when the word is unknown or `localOnly`.
    public func attach(word: String, game: String, identity: UUID, exclusive: Bool = true) -> SecretWordEntry? {
        var result: SecretWordEntry?
        mutate { entries in
            guard let target = entries.firstIndex(where: { $0.word == word }),
                  entries[target].localOnly != true else { return }
            if entries[target].owners[game] == identity { result = entries[target]; return }
            // Whoever this game had filed under the word before (an identity since emptied by
            // "forget me", say) loses it: the word's owner is the person holding it now.
            entries[target].owners[game] = identity
            entries[target].updatedAt = Self.now()
            result = entries[target]
            guard exclusive else { return }
            for i in entries.indices.reversed() where i != target && entries[i].owners[game] == identity {
                entries[i].owners[game] = nil
                if entries[i].owners.isEmpty { entries.remove(at: i) }
            }
        }
        return result
    }

    /// Two of this game's records became one and `from` no longer exists. Its words now name
    /// `to`, so a word the person memorized for either half still opens the merged record, here
    /// and (for a word another game shares) there. Left alone, the word would name nobody, and
    /// the next device to type it would get a brand-new record of its own: how Bignameactress
    /// split again on 2026-11-18.
    public func transfer(game: String, from: UUID, to: UUID) {
        guard from != to else { return }
        mutate { entries in
            for i in entries.indices where entries[i].owners[game] == from {
                entries[i].owners[game] = to
                entries[i].updatedAt = Self.now()
            }
        }
    }

    /// This game's identity is gone ("forget me"). The word survives for the other games.
    public func release(game: String, identity: UUID) {
        mutate { entries in
            for i in entries.indices.reversed() where entries[i].owners[game] == identity {
                entries[i].owners[game] = nil
                if entries[i].owners.isEmpty { entries.remove(at: i) }
            }
        }
    }

    // MARK: Birthdays

    /// This game's record's birthday ("MM-DD"), if any of its words carries one.
    public func birthday(game: String, identity: UUID) -> String? {
        read().first { $0.owners[game] == identity && $0.birthday != nil }?.birthday
    }

    /// Sets (or, with nil, clears) the birthday on every word naming this record, and files
    /// `alias` as a name it can be signed into with. False when the record has no word yet.
    @discardableResult
    public func setBirthday(_ birthday: String?, alias: String?, game: String, identity: UUID) -> Bool {
        var found = false
        mutate { entries in
            for i in entries.indices where entries[i].owners[game] == identity {
                found = true
                entries[i].birthday = birthday
                entries[i].aliases = birthday == nil ? nil : Self.adding(alias, to: entries[i].aliases)
                entries[i].updatedAt = Self.now()
            }
        }
        return found
    }

    /// Files another name for a record that has a birthday: the person renamed themselves.
    public func addAlias(_ alias: String, game: String, identity: UUID) {
        mutate { entries in
            for i in entries.indices where entries[i].owners[game] == identity && entries[i].birthday != nil {
                let updated = Self.adding(alias, to: entries[i].aliases)
                if updated != entries[i].aliases {
                    entries[i].aliases = updated
                    entries[i].updatedAt = Self.now()
                }
            }
        }
    }

    /// Every entry whose birthday and one of whose names match. Several entries can be one
    /// person (a merged record keeps both halves' words); `BirthdaySignIn.people` groups them.
    public func birthdayMatches(alias: String, birthday: String) -> [SecretWordEntry] {
        guard !alias.isEmpty else { return [] }
        return read().filter { $0.birthday == birthday && ($0.aliases ?? []).contains(alias) }
    }

    /// Whether anyone signs in with [alias] plus a birthday, in any game.
    public func aliasHasBirthday(_ alias: String) -> Bool {
        guard !alias.isEmpty else { return false }
        return read().contains { $0.birthday != nil && ($0.aliases ?? []).contains(alias) }
    }

    /// The most names a record keeps: enough for a few renames, few enough that one record
    /// cannot squat on every name at the table.
    static let maxAliases = 6

    private static func adding(_ alias: String?, to aliases: [String]?) -> [String]? {
        var list = aliases ?? []
        guard let alias, !alias.isEmpty else { return list.isEmpty ? nil : list }
        list.removeAll { $0 == alias }
        list.append(alias)
        if list.count > maxAliases { list.removeFirst(list.count - maxAliases) }
        return list
    }

    // MARK: File

    private static func now() -> String { ISO8601DateFormatter().string(from: Date()) }

    private func read() -> [SecretWordEntry] {
        withLock(exclusive: false) { load() }
    }

    private func load() -> [SecretWordEntry] {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return [] }
        return (try? JSONDecoder().decode([SecretWordEntry].self, from: data)) ?? []
    }

    /// Read, change and write back under one exclusive lock, so the two servers never interleave.
    private func mutate(_ change: (inout [SecretWordEntry]) -> Void) {
        withLock(exclusive: true) {
            var entries = load()
            let before = entries
            change(&entries)
            guard entries != before else { return }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            guard let data = try? encoder.encode(entries) else { return }
            let temp = url.appendingPathExtension("rewrite")
            do {
                try data.write(to: temp)
            } catch {
                PersistenceHealth.shared.failed(url, "write the replacement for", error)
                return
            }
            if rename(temp.path, url.path) == 0 {
                PersistenceHealth.shared.succeeded(url)
            } else {
                PersistenceHealth.shared.failed(url, "rename the replacement over", POSIXFailure(code: errno))
            }
        }
    }

    private func withLock<T>(exclusive: Bool, _ body: () -> T) -> T {
        let fd = open(lockURL.path, O_CREAT | O_RDWR, 0o664)
        guard fd >= 0 else { return body() }
        defer { close(fd) }
        _ = flock(fd, exclusive ? LOCK_EX : LOCK_SH)
        defer { _ = flock(fd, LOCK_UN) }
        return body()
    }
}
