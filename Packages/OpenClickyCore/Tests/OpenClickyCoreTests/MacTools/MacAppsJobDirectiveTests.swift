import Foundation
import Testing
@testable import OpenClickyCore

// The start tag's `apps=` field (plan Revision 1 item 8), the record keeping it, and the
// blocks that tell the chat about it.
struct MacAppsJobDirectiveTests {
    private func jobDirective(ofReply reply: String) -> Result<JobDirective, JobDirectiveRejection>? {
        var replyParser = AgentReplyStreamParser(jobShortIDsInRecallBlock: [])
        _ = replyParser.appendStreamedText(reply)
        return replyParser.finishStream().jobDirective
    }

    @Test func theAppsFieldAsksForGroupsInAFixedOrder() {
        #expect(jobDirective(ofReply: "on it. [JOB:start:Plan my week|apps=Reminders, calendar]\nPlan it.")
            == .success(.start(title: "Plan my week", brief: "Plan it.", requestedMacAppGroups: [.calendar, .reminders])))
    }

    // The browser group rides in the same field (M7 plan B9).
    @Test func theAppsFieldAsksForTheBrowser() {
        #expect(jobDirective(ofReply: "on it. [JOB:start:Sum up my tab|apps=browser-read,files]\nSum it up.")
            == .success(.start(title: "Sum up my tab", brief: "Sum it up.", requestedMacAppGroups: [.files, .browserRead])))
    }

    // Every tag written before the field still reads as it did, an unescaped "|" included.
    @Test func tagsWithoutTheFieldReadAsBefore() {
        #expect(jobDirective(ofReply: "ok. [JOB:start:Notes] Write them.") == .success(.start(title: "Notes", brief: "Write them.")))
        #expect(jobDirective(ofReply: "ok. [JOB:start:Pros | cons] Compare.") == .success(.start(title: "Pros | cons", brief: "Compare.")))
        #expect(jobDirective(ofReply: #"ok. [JOB:start:A \|apps=files] Go."#) == .success(.start(title: "A |apps=files", brief: "Go.")))
    }

    // The brief starts after the tag's "]", so nothing in it can ask for apps.
    @Test func theBriefCantSpoofTheField() {
        #expect(jobDirective(ofReply: "ok. [JOB:start:Notes] |apps=contacts,files] Write them.")
            == .success(.start(title: "Notes", brief: "|apps=contacts,files] Write them.")))
        #expect(jobDirective(ofReply: "ok. [JOB:start:Notes]\n[JOB:start:x|apps=files] y")
            == .success(.start(title: "Notes", brief: "[JOB:start:x|apps=files] y")))
    }

    @Test func aBadAppsFieldRefusesTheJob() {
        for writtenField in ["apps=", "apps=calendar,calendar", "apps=mail", "apps=calendar,"] {
            #expect(jobDirective(ofReply: "ok. [JOB:start:Notes|\(writtenField)] Go.") == .failure(.invalidMacAppsField(writtenField)))
        }
        #expect(JobDirectiveRefusal.directiveRejected(.invalidMacAppsField("apps=mail")).spokenLine.contains("Mac apps"))
    }

    @Test func narrowingKeepsOnlyAskedGroupsThatAreSwitchedOn() throws {
        let switchedOn = try #require(MacAppsConnector.definition(helperExecutablePath: "/Applications/OpenClicky.app/Contents/MacOS/openclicky-mac-tools", enabledGroups: [.calendar, .files], grantedConsentFolderPaths: ["/Users/someone/Documents"]))
        let narrowed = try #require(MacAppsConnector.narrowed(switchedOn, toRequestedGroups: [.calendar, .contacts]))
        #expect(narrowed.arguments == ["--group", "calendar", "--granted-folder", "/Users/someone/Documents"])
        #expect(MacAppsConnector.narrowed(switchedOn, toRequestedGroups: [.contacts]) == nil)
        #expect(MacAppsConnector.narrowed(switchedOn, toRequestedGroups: []) == nil)
        #expect(MacAppsConnector.narrowed(JobConnectorTests.makeConnector(), toRequestedGroups: [.calendar]) == nil)
        #expect(ClaudeJobSession.turnDefinition(of: switchedOn, requestedMacAppGroups: []) == nil)
        let userConnector = JobConnectorTests.makeConnector()
        #expect(ClaudeJobSession.turnDefinition(of: userConnector, requestedMacAppGroups: []) == userConnector)
    }

    @Test func olderRecordsAskedForNoApps() throws {
        let jobRecord = JobRecord(id: JobID(uuid: UUID()), title: "Notes", brief: "Write them.", agentKind: .claudeCode, modelIdentifier: "", autonomyLevel: .askEachTime, createdAt: Date(timeIntervalSince1970: 0))
        var encodedRecord = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(jobRecord)) as? [String: Any])
        encodedRecord.removeValue(forKey: "requestedMacAppGroups")
        let decodedRecord = try JSONDecoder().decode(JobRecord.self, from: JSONSerialization.data(withJSONObject: encodedRecord))
        #expect(decodedRecord.requestedMacAppGroups == [])
    }

    @Test func routineRunsWithMacAppsDontDecode() throws {
        let jobRecord = JobRecord(id: JobID(uuid: UUID()), title: "Sweep", brief: "Sort.", agentKind: .claudeCode, modelIdentifier: "", autonomyLevel: .askEachTime, createdAt: Date(timeIntervalSince1970: 0), routineRun: JobRoutineRun(routineID: RoutineID(uuid: UUID()), occurrence: nil), attachedConnectors: [JobAttachedConnector(id: MacAppsConnector.connectorID, displayName: MacAppsConnector.displayName)], requestedMacAppGroups: [.calendar])
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(JobRecord.self, from: JSONEncoder().encode(jobRecord)) }
    }

    @Test func theRecallBlockShowsAJobsApps() throws {
        let macAppsJob = JobRecord(id: JobID(uuid: UUID()), title: "Week", brief: "Plan.", agentKind: .claudeCode, modelIdentifier: "", autonomyLevel: .askEachTime, createdAt: Date(timeIntervalSince1970: 0), attachedConnectors: [JobAttachedConnector(id: MacAppsConnector.connectorID, displayName: MacAppsConnector.displayName)], requestedMacAppGroups: [.calendar, .reminders])
        let plainJob = JobRecord(id: JobID(uuid: UUID()), title: "Notes", brief: "Write.", agentKind: .claudeCode, modelIdentifier: "", autonomyLevel: .askEachTime, createdAt: Date(timeIntervalSince1970: 0))
        let recallBlock = try JobRecallBlock(jobRecordsMostRecentFirst: [macAppsJob, plainJob], newJobAutonomyLevel: .askEachTime)
        #expect(recallBlock.promptText.contains(#""apps":["calendar","reminders"]"#))
        #expect(recallBlock.promptText.components(separatedBy: #""apps""#).count == 2)
    }

    @Test func theAbilitiesBlockListsSwitchedOnGroupsOnlyWhenOneIsOn() throws {
        let abilitiesBlock = try #require(try JobAbilitiesBlock(enabledSkillNames: [], connectorDisplayNames: [], macAppGroups: [.files, .calendar]))
        #expect(abilitiesBlock.promptText.contains(#"{"mac_apps":["calendar","files"]}"#))
        #expect(try JobAbilitiesBlock(enabledSkillNames: [], connectorDisplayNames: [], macAppGroups: []) == nil)
    }
}
