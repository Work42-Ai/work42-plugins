import Foundation
import Testing
import Work42Extension
import Work42PluginKit
@testable import Task42

// MARK: - Fakes

nonisolated struct StubComposer: WidgetComposerService {
    func insert(text: String) async throws {}
    func attach(sourceLabel: String, excerpt: String, body: String) async throws {}
    func clearCommentableSelection() async throws {}
}

nonisolated struct StubIntents: WidgetIntentsService {
    func execute(id: String, params: [String: WidgetJSONValue]) async throws {}
}

nonisolated struct StubPill: WidgetPillService {
    func present(widgetId: String, sessionId: String) async throws {}
    func dismiss(widgetId: String) async throws {}
    func isPresented(widgetId: String) async throws -> Bool { false }
}

/// task42 runs no commands (the extension declares no run-commands): any call is an issue.
nonisolated struct NoShell: WidgetShellService {
    func run(command: String) async throws -> WidgetShellResult {
        Issue.record("task42 ran a command: \(command)")
        return WidgetShellResult(stdout: "", stderr: "", exitCode: 1)
    }
}

/// One session's storage as Work42 keeps it: shared values by "namespace/key", and per-person values by key and person id.
nonisolated final class SessionStore: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: WidgetJSONValue]
    private var perPerson: [String: [String: WidgetJSONValue]] = [:]

    init(_ values: [String: WidgetJSONValue] = [:]) { self.values = values }

    func value(_ key: String) -> WidgetJSONValue? { lock.withLock { values[key] } }
    func people(_ key: String) -> [String: WidgetJSONValue] { lock.withLock { perPerson[key] ?? [:] } }

    func get(_ key: String) -> WidgetJSONValue? { lock.withLock { values[key] } }
    func set(_ key: String, _ value: WidgetJSONValue?) { lock.withLock { values[key] = value } }
    func setPerson(_ key: String, _ person: String, _ value: WidgetJSONValue?) {
        lock.withLock { perPerson[key, default: [:]][person] = value }
    }
}

/// The storage one person's calls reach: writes land in the widget's own namespace, per-person writes under that person's id
/// (as Work42 stamps the actor; the widget never names the person).
nonisolated struct PersonStorage: WidgetStorageService {
    let store: SessionStore
    let namespace: String
    let personId: String

    func get(namespace: String, key: String) async throws -> WidgetJSONValue? { store.get("\(namespace)/\(key)") }
    func list(namespace: String) async throws -> [String: WidgetJSONValue] { [:] }
    func set(key: String, value: WidgetJSONValue) async throws { store.set("\(namespace)/\(key)", value) }
    func delete(key: String) async throws { store.set("\(namespace)/\(key)", nil) }
    func person(key: String) async throws -> WidgetJSONValue? { store.people("\(namespace)/\(key)")[personId] }
    func setPerson(key: String, value: WidgetJSONValue) async throws { store.setPerson("\(namespace)/\(key)", personId, value) }
    func deletePerson(key: String) async throws { store.setPerson("\(namespace)/\(key)", personId, nil) }
    func people(key: String) async throws -> [String: WidgetJSONValue] { store.people("\(namespace)/\(key)") }
}

/// The services of a press or a view, acting as `actor`. No session id or worktree: `activate` must not register this test
/// with the real artifact runtime.
private func services(_ store: SessionStore, as actor: WidgetCollaborator, namespace: String = "plan") -> SessionServices {
    SessionServices(composer: StubComposer(), shell: NoShell(), intents: StubIntents(),
                    storage: PersonStorage(store: store, namespace: namespace, personId: actor.id), pill: StubPill(),
                    actor: actor)
}

private let owner = WidgetCollaborator(id: "yan", displayName: "Yan", role: .owner)
private let reviewer = WidgetCollaborator(id: "ada", displayName: "Ada", role: .member, workflowRoles: ["reviewer"])
private let member = WidgetCollaborator(id: "bob", displayName: "Bob", role: .member)
private let ownerOnIPad = WidgetCollaborator(id: "yan", displayName: "Yan", role: .owner, isPrimaryDevice: false)
private let agent = WidgetCollaborator(id: "agent:claude", displayName: "Claude", kind: .agent)

private let spec: [String: WidgetJSONValue] = ["plan/spec": .string("# Spec\n\nDo the thing.")]

/// A Spec widget activated for `store` as `actor` and loaded, as the extension makes one per session.
@MainActor
private func loadedSpec(_ store: SessionStore, as actor: WidgetCollaborator = owner) async -> SpecWidget {
    let widget = SpecWidget()
    widget.activate(services: services(store, as: actor))
    await widget.load()
    return widget
}

@MainActor
private func approvePlan(_ widget: SpecWidget) throws -> WidgetIntentSpec {
    try #require(widget.intents.first { $0.name == "approvePlan" })
}

private var repositoryRoot: URL {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
}

private func file(_ relativePath: String) throws -> String {
    try String(contentsOf: repositoryRoot.appendingPathComponent(relativePath), encoding: .utf8)
}

// MARK: - The extension runtime contract

@Suite("task42 on the extension runtime")
@MainActor
struct Task42ExtensionTests {

    @Test("the handshake keeps the four widgets' ids, titles, icons and namespaces; only Subtasks has a background agent")
    func handshake() {
        let widgets: [any Work42Widget] = [SpecWidget(), SubtasksWidget(), QAWidget(), TestingPlanWidget()]
        let described = widgets.map { ExtensionWidgetDescription(describing: $0) }
        #expect(described.map(\.id) == ["spec", "subtasks", "qa", "testing-plan"])
        #expect(described.map(\.title) == ["Spec", "Subtasks", "QA", "Testing Plan"])
        #expect(described.map(\.icon) == ["doc.text", "checklist", "testtube.2", "list.bullet.rectangle"])
        #expect(described.map(\.storageNamespace) == ["plan", "plan", nil, "plan"])
        #expect(described.map(\.hasBackgroundAgent) == [false, true, false, false])
        for widget in described {
            #expect(widget.hostBrowser == nil, "\(widget.id) draws its own content, no browser")
            #expect(widget.linkIntents.isEmpty, "\(widget.id)")
            // `.shared` is what makes the Spec's and Testing Plan's highlights visible to the others in the session (3.9.0).
            #expect(widget.collaboration == .default, "\(widget.id)")
        }
        #expect(described[0].scopes.map(\.id) == ["use", "approve"])
        #expect(described[0].intents.map(\.name) == ["approvePlan"])
        #expect(described.dropFirst().allSatisfy { $0.intents.isEmpty })
    }

    @Test("Approve Plan crosses the boundary with its audience, per-viewer state and confirmed tap; agents may not press it")
    func approvePlanDescription() throws {
        let description = ExtensionIntentDescription(describing: try approvePlan(SpecWidget()))
        #expect(description.title == "Approve Plan")
        #expect(description.icon == "checkmark.seal.fill")
        #expect(description.placement == ["actionArea", "palette"])
        #expect(description.actionAreaStyle == "labeled")
        #expect(description.requires == "approve")
        #expect(description.audience == WidgetAudience([.owners, .role("reviewer")]))
        #expect(description.hasConfirmedTap == true)
        #expect(description.perViewer == true)
        #expect(description.agentsAllowed == nil)
    }

    @Test("who may press: the owner (any device of theirs) and reviewers; not a plain member, not an agent")
    func audience() throws {
        let intent = try approvePlan(SpecWidget())
        #expect(intent.permits(owner))
        #expect(intent.permits(ownerOnIPad), "task42 does not ask for the primary device")
        #expect(intent.permits(reviewer))
        #expect(!intent.permits(member))
        #expect(!intent.permits(agent))
    }

    @Test("no spec: nobody can approve, and a press writes nothing")
    func noSpec() async throws {
        let store = SessionStore()
        let widget = await loadedSpec(store)
        let intent = try approvePlan(widget)
        #expect(!intent.isEnabled(for: owner))
        #expect(!intent.isEnabled(for: reviewer))
        try await intent.performWithServices?(services(store, as: owner))
        #expect(store.value("plan/approved_at") == nil)
        #expect(store.people("plan/approved").isEmpty)
    }

    @Test("the owner's press approves the plan under their own id; the button confirms for them only; revoke takes it all back")
    func ownerApprovesAndRevokes() async throws {
        let store = SessionStore(spec)
        let widget = await loadedSpec(store)
        let intent = try approvePlan(widget)
        #expect(intent.title(for: owner) == "Approve Plan")
        #expect(intent.title(for: reviewer) == "Approve as reviewer")
        #expect(intent.isEnabled(for: owner))

        try await intent.performWithServices?(services(store, as: owner))
        #expect(Set(store.people("plan/approved").keys) == ["yan"])
        #expect(store.value("plan/approved_by") == .string("Yan"))
        #expect(store.value("plan/approved_at") != nil, "the In-Progress gate reads plan/approved_at")
        #expect(intent.title(for: owner) == "Plan approved")
        #expect(intent.isConfirmed(for: owner))
        #expect(!intent.isEnabled(for: owner))
        #expect(!intent.isConfirmed(for: reviewer), "an approval is confirmed for the person who gave it")
        #expect(intent.title(for: reviewer) == "Approve as reviewer")

        try await intent.onConfirmedTap?(services(store, as: owner))
        #expect(store.people("plan/approved").isEmpty)
        #expect(store.value("plan/approved_at") == nil)
        #expect(store.value("plan/approved_by") == nil)
        #expect(intent.title(for: owner) == "Approve Plan")
        #expect(!intent.isConfirmed(for: owner))
    }

    @Test("a reviewer's press is theirs: plan/reviewed under their id, plan/approved_by and the gate untouched")
    func reviewerSignsOff() async throws {
        let store = SessionStore(spec)
        // The owner's Mac shows the widget; the reviewer presses from their iPad. Work42 runs the press with their actor.
        let widget = await loadedSpec(store, as: owner)
        let intent = try approvePlan(widget)

        try await intent.performWithServices?(services(store, as: reviewer))
        #expect(Set(store.people("plan/reviewed").keys) == ["ada"])
        #expect(store.people("plan/approved").isEmpty)
        #expect(store.value("plan/approved_by") == nil)
        #expect(store.value("plan/approved_at") == nil)
        #expect(intent.title(for: reviewer) == "Approved as reviewer")
        #expect(intent.isConfirmed(for: reviewer))
        #expect(intent.title(for: owner) == "Approve Plan", "the owner still sees their own button")
        #expect(!intent.isConfirmed(for: owner))

        // Another instance (the scene of another session window, or after the extension restarts) reads the same people.
        let reloaded = await loadedSpec(store, as: owner)
        #expect(reloaded.reviewers == ["ada"])
        #expect(reloaded.approvers.isEmpty)

        try await intent.onConfirmedTap?(services(store, as: reviewer))
        #expect(store.people("plan/reviewed").isEmpty)
        #expect(intent.title(for: reviewer) == "Approve as reviewer")
    }

    @Test("owner and reviewer approvals live side by side, and revoking one leaves the other")
    func bothApprovals() async throws {
        let store = SessionStore(spec)
        let widget = await loadedSpec(store)
        let intent = try approvePlan(widget)
        try await intent.performWithServices?(services(store, as: owner))
        try await intent.performWithServices?(services(store, as: reviewer))
        #expect(Set(store.people("plan/approved").keys) == ["yan"])
        #expect(Set(store.people("plan/reviewed").keys) == ["ada"])

        try await intent.onConfirmedTap?(services(store, as: reviewer))
        #expect(store.people("plan/reviewed").isEmpty)
        #expect(store.value("plan/approved_at") != nil, "a reviewer's revoke never reopens the owner's gate")
        #expect(intent.isConfirmed(for: owner))
    }

    @Test("Testing Plan and QA read their documents from storage")
    func documentsLoad() async {
        let store = SessionStore(["plan/testing": .string("1. Do it."), "qa/report": .string("All green.")])
        let testing = TestingPlanWidget()
        testing.activate(services: services(store, as: owner))
        await testing.load()
        #expect(testing.plan == "1. Do it.")

        let qa = QAWidget()
        qa.activate(services: services(store, as: owner, namespace: "qa"))
        await qa.load()
        #expect(qa.report == "All green.")
    }

    @Test("Subtasks: older rows decode, and marking one done writes plan/subtasks back")
    func subtasksRoundTrip() async throws {
        let rows: WidgetJSONValue = .array([
            .object(["id": .string("s1"), "title": .string("First"), "description": .string("Why"), "done": .bool(false)]),
            .object(["id": .string("s2"), "title": .string("Second")]),
        ])
        let store = SessionStore(["plan/subtasks": rows])
        let widget = SubtasksWidget()
        widget.activate(services: services(store, as: owner))
        await widget.load()
        #expect(widget.subtasks == [
            PluginSubtask(id: "s1", title: "First", description: "Why", done: false),
            PluginSubtask(id: "s2", title: "Second", description: "", done: false),
        ])

        await widget.toggleDone(widget.subtasks[1])
        let reloaded = SubtasksWidget()
        reloaded.activate(services: services(store, as: owner))
        await reloaded.load()
        #expect(reloaded.subtasks.map(\.done) == [false, true])

        await reloaded.delete(reloaded.subtasks[0])
        let afterDelete = SubtasksWidget()
        afterDelete.activate(services: services(store, as: owner))
        await afterDelete.load()
        #expect(afterDelete.subtasks.map(\.id) == ["s2"])
    }

    @Test("the manifest is an extension on SDK 4.0.0 with the artifacts folder and no commands; the hook and dylib entry points are gone")
    func manifest() throws {
        let yaml = try file("task42/plugin.yaml")
        #expect(yaml.contains("name: task42\n"))
        #expect(yaml.contains("version: 1.1.1"))
        #expect(yaml.contains("sdk_version: 4.0.0"))
        #expect(yaml.contains("runtime: extension"))
        #expect(yaml.contains("extension_bundle_id: com.work42.task42.extension"))
        #expect(yaml.contains("  - path: ~/.work42/artifacts\n    mode: read-write"))
        #expect(!yaml.contains("permissions:"), "task42 runs no commands")
        #expect(!yaml.contains("global_skills"))
        #expect(yaml.contains("requires: [github]"))

        let sessionType = try file("task42/session-types/task.json")
        for widget in ["spec", "subtasks", "qa", "testing-plan"] {
            let declaration = try file("task42/widgets/\(widget)/widget.yaml")
            #expect(declaration.contains("id: \(widget)\n"))
            #expect(declaration.contains("title: "))
            #expect(declaration.contains("mcps: []"))
            #expect(declaration.contains("skills: []"))
            #expect(sessionType.contains("\"widget:\(widget)\""), "the task session type shows \(widget)")
            #expect(!FileManager.default.fileExists(atPath: repositoryRoot.appendingPathComponent("task42/widgets/\(widget)/Sources").path))
        }
        #expect(!FileManager.default.fileExists(atPath: repositoryRoot.appendingPathComponent("task42/Sources").path),
                "the onCreate To-Do hook is gone")

        for source in ["SpecWidget.swift", "SubtasksWidget.swift", "QAWidget.swift", "TestingPlanWidget.swift", "Extension.swift"] {
            let text = try file("task42/extension/Sources/\(source)")
            #expect(!text.contains("@_cdecl"), "\(source)")
            #expect(!text.contains("todo42"), "\(source): the To-Dos feature is being removed")
            #expect(!text.contains(".shell."), "\(source): no commands")
            #expect(!text.contains("UserDefaults"), "\(source): the app's defaults are out of reach in the sandbox")
            #expect(!text.contains("homeDirectoryForCurrentUser"), "\(source): that is the sandbox container")
        }
        let ext = try file("task42/extension/Sources/Extension.swift")
        for widget in ["spec", "subtasks", "qa", "testing-plan"] {
            #expect(ext.contains("ExtensionWidgetFactory(\"\(widget)\")"))
        }
        #expect(!ext.contains("sessionHooks"))
    }

    @Test("the documents keep their comment keys, so comments anchor and mark as in process")
    func commentKeys() throws {
        #expect(try file("task42/extension/Sources/SpecWidget.swift").contains(#"commentKey: "plan/spec""#))
        #expect(try file("task42/extension/Sources/TestingPlanWidget.swift").contains(#"commentKey: "plan/testing""#))
    }
}
