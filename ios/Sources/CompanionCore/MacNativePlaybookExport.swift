#if os(macOS)
import Foundation

/// The Markdown playbook a Mac with no harness exports (BF-2730).
///
/// This is the harness's own export, built from the app's own store:
/// `server/package-export.ts` projects a workspace into a package,
/// `server/bot-package.ts` validates it and renders it as Markdown, and
/// `POST /api/teams/export` answers `{name, members, markdown}`.  A reader
/// of the file cannot tell which route wrote it.
///
/// The export keeps portable setup.  Private runtime state stays in the
/// store, including ids, paths, engine selections, provider sessions,
/// permissions, transcripts, and a schedule's live state.
public enum MacNativePlaybookExport {
    /// One bot as the export reads it.
    public struct Bot: Equatable, Sendable {
        public let id: String
        public let name: String
        public let title: String
        public let description: String
        public let color: String
        public let mascotExpression: String?
        public let hidden: Bool
        public let chiefOfStaff: Bool
        public let createdAt: Double
        public let playbooks: [Playbook]
        public let requiredApps: [RequiredApp]
    }

    /// One installed playbook a bot carries.
    public struct Playbook: Equatable, Sendable {
        public let key: String
        public let name: String
        public let summary: String
        public let triggers: [String]
        public let instructions: String

        /// The same playbook with its text trimmed, the way the package
        /// schema reads it.
        var trimmed: Playbook {
            Playbook(
                key: key,
                name: name.trimmed,
                summary: summary.trimmed,
                triggers: triggers.map { $0.trimmed },
                instructions: instructions.trimmed
            )
        }
    }

    /// One connected app a bot needs, kept as setup intent only.
    public struct RequiredApp: Equatable, Sendable {
        public let slug: String
        public let label: String
        public let reason: String
        public let optional: Bool?
    }

    /// The file the export saves.
    public struct Document: Equatable, Sendable {
        public let name: String
        public let members: Int
        public let markdown: String
        /// The bots whose stored record could not be read, so they are not in
        /// the file.  The export says so rather than losing them quietly.
        public let skippedBots: [String]
    }

    /// The named colors a package may carry, with the hex the app paints
    /// them (`src/lib/mascot.ts`).
    public static let colors: [(name: String, hex: String)] = [
        ("green", "#009957"),
        ("blue", "#377FE6"),
        ("red", "#D94B52"),
        ("orange", "#E78531"),
        ("purple", "#8057C8"),
        ("cyan", "#0EA5C6"),
        ("pink", "#D84F8B"),
        ("yellow", "#D8A729"),
        ("teal", "#01A492"),
        ("coral", "#E5634E"),
        ("white", "#E8EAED"),
        ("black", "#2D3036"),
    ]

    /// Builds the playbook from the store.
    ///
    /// `teamName` and `authorName` are the harness's own inputs:  the route
    /// reads them from the workspace profile, which the native store does not
    /// keep, so the defaults are the harness's fallbacks.
    public static func playbook(
        database: DatabaseService,
        teamName: String? = nil,
        authorName: String? = nil
    ) async throws -> Document {
        let read = try await readBots(database)
        let rooms = try await database.loadNativeRooms()
            + (try await database.loadRooms()).compactMap { record -> Room? in
                guard let data = record.rawJSON.data(using: .utf8),
                      let room = try? JSONDecoder().decode(Room.self, from: data),
                      NativeDesktopFleetSource.matchesStoredRoomIdentity(room, record: record) else { return nil }
                return room
            }
        let routines = try await readRoutines(database)
        let name = teamName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "My BotFleet Team"
        let author = authorName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "BotFleet user"
        let built = try document(name: name, authorName: author, bots: read.bots, rooms: rooms, routines: routines)
        return Document(
            name: built.name,
            members: built.members,
            markdown: built.markdown,
            skippedBots: read.skipped
        )
    }

    /// The package the harness would have built, and the Markdown it
    /// renders to.
    public static func document(
        name: String,
        authorName: String,
        bots: [Bot],
        rooms: [Room] = [],
        routines: [Routine]
    ) throws -> Document {
        let visible = bots.filter { !$0.hidden }
        guard !visible.isEmpty else { throw MacFileExportError.noBotsToExport }

        // The harness puts a new bot at the head of its roster, so the
        // store's rows are read newest first here.  Bots made in the same
        // millisecond keep the store's order, as the roster keeps theirs.
        let ordered = visible.enumerated().sorted { lhs, rhs in
            lhs.element.createdAt == rhs.element.createdAt
                ? lhs.offset < rhs.offset
                : lhs.element.createdAt > rhs.element.createdAt
        }.map(\.element)

        var packageKeys = Set<String>()
        var idToKey: [String: String] = [:]
        for (index, bot) in ordered.enumerated() {
            idToKey[bot.id] = portableKey(bot.name, fallback: "bot-\(index + 1)", used: &packageKeys)
        }

        var playbooks: [Playbook] = []
        // The text of each exported playbook as it was stored, so two bots
        // that share one are compared the way the harness compares them.
        var storedText: [Playbook] = []
        var playbookKeys = Set<String>()
        var agentPlaybooks: [String: [String]] = [:]
        // The exported playbooks for each stored key, so a playbook two bots
        // share is exported once even when its stored key is not already
        // portable.  A stored key can carry more than one playbook, so every
        // one of them is kept, and a bot that carries the same text again
        // finds the one it shares.
        var exportedByStoredKey: [String: [Int]] = [:]
        for bot in ordered {
            let agentKey = idToKey[bot.id] ?? ""
            var assigned: [String] = []
            for stored in bot.playbooks {
                let playbook = stored.trimmed
                let candidates = exportedByStoredKey[stored.key] ?? []
                if let index = candidates.first(where: { samePlaybook(stored, storedText[$0]) }) {
                    assigned.append(playbooks[index].key)
                    continue
                }
                var key = stored.key
                if !candidates.isEmpty {
                    key = "\(agentKey)-\(stored.key)"
                }
                key = portableKey(key, fallback: "\(agentKey)-playbook", used: &playbookKeys)
                if !playbooks.contains(where: { $0.key == key }) {
                    playbooks.append(Playbook(
                        key: key,
                        name: playbook.name,
                        summary: playbook.summary,
                        triggers: playbook.triggers,
                        instructions: playbook.instructions
                    ))
                    storedText.append(stored)
                    exportedByStoredKey[stored.key, default: []].append(playbooks.count - 1)
                }
                assigned.append(key)
            }
            agentPlaybooks[bot.id] = assigned
        }

        var requirements: [RequiredApp] = []
        var requirementSlugs = Set<String>()
        for bot in ordered {
            for app in bot.requiredApps where !requirementSlugs.contains(app.slug) {
                requirementSlugs.insert(app.slug)
                requirements.append(app)
            }
        }

        var roomKeys = Set<String>()
        var packageRooms: [PackageRoom] = []
        for (index, room) in rooms.filter({ !$0.isBotToBot }).enumerated() {
            let members = room.memberIds.compactMap { idToKey[$0] }
            guard !members.isEmpty else { continue }

            let responder: PackageRoom.Responder
            switch room.defaultResponder.kind {
            case "member":
                let agent = room.defaultResponder.botId.flatMap { idToKey[$0] }
                responder = agent.map(PackageRoom.Responder.agent) ?? .mentions
            case "everyone":
                responder = .everyone
            default:
                responder = .mentions
            }
            packageRooms.append(PackageRoom(
                key: portableKey(room.name, fallback: "room-\(index + 1)", used: &roomKeys),
                name: room.name.trimmed,
                members: members,
                bulletin: room.bulletin.trimmed.nilIfEmpty,
                responder: responder
            ))
        }

        var routineKeys = Set<String>()
        var packageRoutines: [PackageRoutine] = []
        for (index, routine) in routines.enumerated() {
            guard let agent = idToKey[routine.botId] else { continue }
            var schedule: MacPackageYAML.Node
            switch routine.schedule.type {
            case .once:
                schedule = .map([("type", .string("once")), ("at", .int(Int(routine.schedule.at ?? 0)))])
            default:
                var daily: [(String, MacPackageYAML.Node)] = [
                    ("type", .string("daily")),
                    ("time", .string(routine.schedule.time ?? "09:00")),
                    ("weekdays", .list((routine.schedule.weekdays ?? [1, 2, 3, 4, 5]).map { .int($0) })),
                ]
                // A schedule the host resolved carries no timezone, because
                // the recipient's clock is not the host's.
                if let zone = routine.schedule.timeZone, routine.scheduleTimeZoneSource != "host" {
                    daily.append(("timeZone", .string(zone)))
                }
                schedule = .map(daily)
            }
            let scheduleText: String
            if routine.schedule.type == .once {
                scheduleText = "once at \(Int(routine.schedule.at ?? 0))"
            } else {
                let weekdays = (routine.schedule.weekdays ?? [1, 2, 3, 4, 5]).map(String.init).joined(separator: ", ")
                let zone = (routine.schedule.timeZone ?? "").isEmpty || routine.scheduleTimeZoneSource == "host"
                    ? "recipient local time"
                    : routine.schedule.timeZone ?? "recipient local time"
                scheduleText = "\(routine.schedule.time ?? "09:00") on weekdays \(weekdays) (\(zone))"
            }
            packageRoutines.append(PackageRoutine(
                key: portableKey(routine.name.trimmed, fallback: "routine-\(index + 1)", used: &routineKeys),
                name: routine.name.trimmed,
                agent: agent,
                prompt: routine.prompt.trimmed,
                runOn: routine.runOn == "maus" ? "bot" : routine.runOn,
                schedule: schedule,
                scheduleText: scheduleText,
                durationMinutes: routine.durationMinutes,
                enabledAfterInstall: false
            ))
        }

        let chief = ordered.first(where: { $0.chiefOfStaff }).flatMap { idToKey[$0.id] }
        var agents: [PackageAgent] = ordered.map { bot in
            var appearance: [(String, MacPackageYAML.Node)] = [("color", .string(namedColor(bot.color)))]
            if let expression = bot.mascotExpression?.trimmed.nilIfEmpty {
                appearance.append(("mascotExpression", .string(expression)))
            }
            let assigned = agentPlaybooks[bot.id] ?? []
            return PackageAgent(
                key: idToKey[bot.id] ?? "",
                name: bot.name.trimmed,
                title: bot.title.trimmed,
                description: bot.description.trimmed,
                appearance: .map(appearance),
                playbooks: assigned.isEmpty ? nil : .list(assigned.map { .string($0) }),
                playbooksText: assigned.isEmpty
                    ? ""
                    : "**Use these playbooks:** \(assigned.map { "`\($0)`" }.joined(separator: ", "))"
            )
        }

        // The package's key order is the harness's schema order, so the
        // frontmatter reads the same way.
        var package: [(String, MacPackageYAML.Node)] = [
            ("id", .string(packageID(name))),
            ("release", .string("1.0.0")),
            ("name", .string(name)),
            ("tagline", .string("A portable BotFleet setup with \(ordered.count) \(ordered.count == 1 ? "bot" : "bots").")),
            ("summary", .string("Exported from BotFleet. Review the roles, rooms, playbooks, connector requirements, and paused routines before sharing or publishing.")),
            ("category", .string("Community")),
            ("author", .map([("name", .string(authorName))])),
            ("license", .string("Unspecified")),
            ("outcomes", .list([.string("Recreate this bot setup without copying private runtime state.")])),
            ("setupMinutes", .int(min(240, max(2, ordered.count + requirements.count * 2)))),
            ("requirements", .map([
                ("apps", .list(requirements.map { app in
                    .map([
                        ("slug", .string(app.slug)),
                            ("label", .string(app.label.trimmed)),
                        ("reason", .string(app.reason.trimmed)),
                    ] + (app.optional.map { [("optional", MacPackageYAML.Node.bool($0))] } ?? []))
                })),
                ("capabilities", .list([])),
            ])),
            ("agents", .list(agents.map(\.node))),
        ]
        if let chief {
            package.append(("chiefOfStaff", .string(chief)))
        }
        if !packageRooms.isEmpty {
            package.append(("rooms", .list(packageRooms.map(\.node))))
        }
        if !packageRoutines.isEmpty {
            package.append(("routines", .list(packageRoutines.map(\.node))))
        }
        if !playbooks.isEmpty {
            package.append(("playbooks", .list(playbooks.map { playbook in
                .map([
                    ("key", .string(playbook.key)),
                    ("name", .string(playbook.name.trimmed)),
                    ("summary", .string(playbook.summary.trimmed)),
                    ("triggers", .list(playbook.triggers.map { .string($0.trimmed) })),
                    ("instructions", .string(playbook.instructions.trimmed)),
                ])
            })))
        }

        var frontmatter: [(String, MacPackageYAML.Node)] = [("botmrr", .int(1))]
        frontmatter.append(contentsOf: package)
        let yaml = MacPackageYAML.stringify(.map(frontmatter))

        return Document(
            name: name,
            members: ordered.count,
            markdown: render(
                yaml: yaml,
                name: name,
                tagline: "A portable BotFleet setup with \(ordered.count) \(ordered.count == 1 ? "bot" : "bots").",
                summary: "Exported from BotFleet. Review the roles, rooms, playbooks, connector requirements, and paused routines before sharing or publishing.",
                outcomes: ["Recreate this bot setup without copying private runtime state."],
                requirements: requirements,
                agents: agents,
                rooms: packageRooms,
                routines: packageRoutines,
                playbooks: playbooks,
                chiefOfStaff: chief
            ),
            skippedBots: []
        )
    }

    // MARK: - The package's own shapes

    /// One agent in the package.
    struct PackageAgent {
        let key: String
        let name: String
        let title: String
        let description: String
        let appearance: MacPackageYAML.Node
        let playbooks: MacPackageYAML.Node?
        /// The line that names the agent's playbooks, as the body reads it.
        let playbooksText: String

        var node: MacPackageYAML.Node {
            var pairs: [(String, MacPackageYAML.Node)] = [("key", .string(key)), ("name", .string(name))]
            if !title.isEmpty { pairs.append(("title", .string(title))) }
            if !description.isEmpty { pairs.append(("description", .string(description))) }
            pairs.append(("appearance", appearance))
            if let playbooks { pairs.append(("playbooks", playbooks)) }
            return .map(pairs)
        }
    }

    /// One shared room in the package.
    struct PackageRoom {
        enum Responder {
            case agent(String)
            case everyone
            case mentions

            var node: MacPackageYAML.Node {
                switch self {
                case .agent(let key): return .map([("kind", .string("agent")), ("agent", .string(key))])
                case .everyone: return .map([("kind", .string("everyone"))])
                case .mentions: return .map([("kind", .string("mentions"))])
                }
            }

            var text: String {
                switch self {
                case .agent(let key): return "`\(key)`"
                case .everyone: return "everyone"
                case .mentions: return "mentions"
                }
            }
        }

        let key: String
        let name: String
        let members: [String]
        let bulletin: String?
        let responder: Responder

        var node: MacPackageYAML.Node {
            var pairs: [(String, MacPackageYAML.Node)] = [
                ("key", .string(key)),
                ("name", .string(name)),
                ("members", .list(members.map { .string($0) })),
            ]
            if let bulletin { pairs.append(("bulletin", .string(bulletin))) }
            pairs.append(("defaultResponder", responder.node))
            return .map(pairs)
        }
    }

    /// One routine in the package.
    struct PackageRoutine {
        let key: String
        let name: String
        let agent: String
        let prompt: String
        let runOn: String
        let schedule: MacPackageYAML.Node
        /// The schedule as the body reads it.
        let scheduleText: String
        let durationMinutes: Int
        let enabledAfterInstall: Bool

        var node: MacPackageYAML.Node {
            .map([
                ("key", .string(key)),
                ("name", .string(name)),
                ("agent", .string(agent)),
                ("prompt", .string(prompt)),
                ("runOn", .string(runOn)),
                ("schedule", schedule),
                ("durationMinutes", .int(durationMinutes)),
                ("enabledAfterInstall", .bool(enabledAfterInstall)),
            ])
        }
    }

    // MARK: - The rules the harness applies

    /// The package's own id:  the team name as one portable key.
    static func packageID(_ name: String) -> String {
        var used = Set<String>()
        return portableKey(name, fallback: "botfleet-package", used: &used)
    }

    /// A name as one portable key:  letters and digits stay, each run of
    /// anything else becomes one hyphen, and one hyphen at either end is
    /// dropped.  A name with nothing left takes the fallback, and a name
    /// already taken takes a numbered suffix.
    public static func portableKey(_ value: String, fallback: String, used: inout Set<String>) -> String {
        let folded = value.decomposedStringWithCompatibilityMapping
        var scalars = ""
        for scalar in folded.unicodeScalars {
            if scalar.value >= 0x0300 && scalar.value <= 0x036F { continue }
            scalars.unicodeScalars.append(scalar)
        }
        var slug = ""
        var pendingSeparator = false
        for scalar in scalars.lowercased().unicodeScalars {
            let isAlphanumeric = (scalar.value >= 97 && scalar.value <= 122) || (scalar.value >= 48 && scalar.value <= 57)
            if isAlphanumeric {
                if pendingSeparator { slug.append("-") }
                pendingSeparator = false
                slug.unicodeScalars.append(scalar)
            } else {
                pendingSeparator = true
            }
        }
        if slug.hasPrefix("-") { slug.removeFirst() }
        if slug.hasSuffix("-") { slug.removeLast() }
        let stem = String(slug.prefix(48))
        let base = stem.isEmpty ? fallback : stem
        var key = base
        var suffix = 2
        while used.contains(key) {
            key = "\(base)-\(suffix)"
            suffix += 1
        }
        used.insert(key)
        return key
    }

    /// Two playbooks are the same one when their whole content matches.
    static func samePlaybook(_ a: Playbook, _ b: Playbook) -> Bool {
        a.name == b.name && a.summary == b.summary && a.instructions == b.instructions
            && a.triggers.joined(separator: "\n") == b.triggers.joined(separator: "\n")
    }

    /// The named color a stored color stands for.
    ///
    /// A bot saved by the harness carries a name ("purple");  one the native
    /// engine created carries the hex the app paints ("#4f46e5").  A hex is
    /// mapped to the named color it is closest to, so the file carries a color
    /// the package format can hold.
    public static func namedColor(_ color: String) -> String {
        let trimmed = color.trimmingCharacters(in: .whitespacesAndNewlines)
        if colors.contains(where: { $0.name == trimmed }) { return trimmed }
        guard let value = rgb(trimmed) else { return "blue" }
        let nearest = colors.min { distance(value, rgb($0.hex) ?? (0, 0, 0)) < distance(value, rgb($1.hex) ?? (0, 0, 0)) }
        return nearest?.name ?? "blue"
    }

    private static func rgb(_ hex: String) -> (Int, Int, Int)? {
        var value = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("#") { value.removeFirst() }
        guard value.count == 6, let number = Int(value, radix: 16) else { return nil }
        return ((number >> 16) & 0xFF, (number >> 8) & 0xFF, number & 0xFF)
    }

    private static func distance(_ a: (Int, Int, Int), _ b: (Int, Int, Int)) -> Int {
        let dr = a.0 - b.0, dg = a.1 - b.1, db = a.2 - b.2
        return dr * dr + dg * dg + db * db
    }

    // MARK: - The Markdown

    /// The harness's rendered document:  the frontmatter that makes the
    /// import deterministic, then the body any agent system can run.
    static func render(
        yaml: String,
        name: String,
        tagline: String,
        summary: String,
        outcomes: [String],
        requirements: [RequiredApp],
        agents: [PackageAgent],
        rooms: [PackageRoom],
        routines: [PackageRoutine],
        playbooks: [Playbook],
        chiefOfStaff: String?
    ) -> String {
        let agentSections = agents.map { agent in
            [
                "### \(agent.name) — \(agent.title.isEmpty ? "Specialist" : agent.title)",
                "**Role key:** `\(agent.key)`",
                agent.playbooksText,
                agent.description,
            ].filter { !$0.isEmpty }.joined(separator: "\n\n")
        }.joined(separator: "\n\n")

        let roomSections = rooms.map { room in
            [
                "### \(room.name)",
                "**Members:** \(room.members.map { "`\($0)`" }.joined(separator: ", "))",
                "**Default responder:** \(room.responder.text)",
                "",
                room.bulletin ?? "",
            ].joined(separator: "\n\n")
        }.joined(separator: "\n\n")

        let routineSections = routines.map { routine in
            [
                "### \(routine.name)",
                "**Owner:** `\(routine.agent)`  ",
                "**Schedule:** \(routine.scheduleText)  ",
                "**Initial state:** paused — the user must enable it",
                "",
                routine.prompt,
            ].joined(separator: "\n")
        }.joined(separator: "\n\n")

        let playbookSections = playbooks.map { playbook in
            [
                "### \(playbook.name)",
                "**Playbook key:** `\(playbook.key)`  ",
                "**Use when:** \(playbook.triggers.joined(separator: ", "))",
                "",
                playbook.summary,
                "",
                playbook.instructions,
            ].joined(separator: "\n")
        }.joined(separator: "\n\n")

        let connections = requirements.isEmpty
            ? "- No connected apps are required."
            : requirements.map { app in
                let optional = app.optional == true ? " (optional)" : ""
                return "- **\(app.label)\(optional):** \(app.reason)"
            }.joined(separator: "\n")

        var body = ""
        body += "---\n\(yaml)\n---\n\n"
        body += "# \(name)\n\n"
        body += "\(tagline)\n\n"
        body += "> **Give this file to your Chief of Staff.** It is the complete team blueprint. Any agent system can run it; BotFleet can also install it directly.\n\n"
        body += "## Activation\n\n"
        body += "You are the Chief of Staff for this blueprint. Read the whole document before acting. Confirm the user's goal and any missing inputs, then create or delegate to the specialist roles below. Preserve their names, ownership, boundaries, shared-room rules, and playbooks. If your platform cannot literally spawn agents, perform the roles one at a time and keep their outputs clearly separated.\n\n"
        body += "Never request pasted passwords or secret keys. Use the platform's normal connection flow. Do not send messages, publish content, spend money, delete data, or enable a schedule without the user's explicit approval. All routines start paused.\n\n"
        body += "## Mission\n\n"
        body += "\(summary)\n\n"
        body += "## Outcomes\n\n"
        body += outcomes.map { "- \($0)" }.joined(separator: "\n") + "\n\n"
        body += "## Connections\n\n"
        body += "\(connections)\n\n"
        body += "## Team\n\n"
        body += "\(agentSections)\n\n"
        body += "## Chief of Staff\n\n"
        body += "The Chief of Staff role is `\(chiefOfStaff ?? agents.first?.key ?? "")`. This role owns delegation, synthesis, conflict resolution, and the final answer to the user.\n"
        if !roomSections.isEmpty {
            body += "\n## Shared rooms\n\n\(roomSections)\n"
        }
        if !routineSections.isEmpty {
            body += "\n## Suggested routines\n\n\(routineSections)\n"
        }
        if !playbookSections.isEmpty {
            body += "\n## Playbooks\n\n\(playbookSections)\n"
        }
        body += "\n## Completion rule\n\n"
        body += "Return one clear result to the user, distinguish evidence from inference, cite source links when the work uses external material, and state what still needs human approval or a connected app.\n"
        return body
    }

    // MARK: - The store

    /// The store's bots, as the export reads them, and the ones whose
    /// record could not be read.
    static func readBots(_ database: DatabaseService) async throws -> (bots: [Bot], skipped: [String]) {
        let records = try await database.loadBots()
        var bots: [Bot] = []
        var skipped: [String] = []
        for record in records {
            guard let data = record.rawJSON.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                // The file would lose this bot without saying so, so it is
                // named in what the export leaves out.
                skipped.append(record.name)
                continue
            }
            let id = object["id"] as? String ?? record.id
            let name = object["name"] as? String ?? record.name
            let color = object["color"] as? String ?? "blue"
            let playbooks = (object["playbooks"] as? [[String: Any]] ?? []).map { item in
                Playbook(
                    key: item["key"] as? String ?? "",
                    name: item["name"] as? String ?? "",
                    summary: item["summary"] as? String ?? "",
                    triggers: item["triggers"] as? [String] ?? [],
                    instructions: item["instructions"] as? String ?? ""
                )
            }
            let requiredApps = ((object["installedPackage"] as? [String: Any])?["requiredApps"] as? [[String: Any]] ?? []).map { item in
                RequiredApp(
                    slug: item["slug"] as? String ?? "",
                    label: item["label"] as? String ?? "",
                    reason: item["reason"] as? String ?? "",
                    optional: item["optional"] as? Bool
                )
            }
            bots.append(Bot(
                id: id,
                name: name,
                title: object["title"] as? String ?? "",
                description: object["description"] as? String ?? "",
                color: color,
                mascotExpression: object["mascotExpression"] as? String,
                hidden: (object["hidden"] as? Bool) == true,
                chiefOfStaff: (object["chiefOfStaff"] as? Bool) == true,
                createdAt: record.createdAt,
                playbooks: playbooks,
                requiredApps: requiredApps
            ))
        }
        return (bots, skipped)
    }

    /// The store's routines, as the export reads them.
    static func readRoutines(_ database: DatabaseService) async throws -> [Routine] {
        let records = try await database.loadRoutines()
        let decoder = JSONDecoder()
        return records.compactMap { record in
            guard let data = record.rawJSON.data(using: .utf8) else { return nil }
            return try? decoder.decode(Routine.self, from: data)
        }
    }
}

extension String {
    /// The string itself, or nil when it holds nothing.
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }

    /// The string without its surrounding whitespace, the way the package
    /// schema reads every text it holds.
    var trimmed: String {
        trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
#endif
