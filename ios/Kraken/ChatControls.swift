import SwiftUI

struct ModelPicker: View {
    let store: KrakenStore
    @Environment(\.dismiss) private var dismiss
    @State private var model = ""
    @State private var effort = ""

    private var selected: Record {
        store.models.first { $0.string("model_id") == model } ?? [:]
    }

    var body: some View {
        NavigationStack {
            Form {
                if store.models.isEmpty { Text("No models available").foregroundStyle(.secondary) }
                else {
                    Picker("Model", selection: $model) {
                        ForEach(store.models, id: \.modelID) { row in
                            Text(row.string("label")).tag(row.string("model_id"))
                        }
                    }
                    if let efforts = selected["efforts"] as? [String], !efforts.isEmpty {
                        Picker("Effort", selection: $effort) {
                            Text("Default").tag("")
                            ForEach(efforts, id: \.self) { Text($0.capitalized).tag($0) }
                        }
                    }
                }
            }
            .navigationTitle("Model settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task { await store.run {
                            _ = try await store.action(["type": "change_model",
                                                        "model": ["model_id": model, "effort": (effort.isEmpty ? nil : effort) as Any? ?? NSNull()]])
                            dismiss()
                        } }
                    }.disabled(model.isEmpty || store.busy || !store.canEdit)
                }
            }
        }
        .onChange(of: model) { _, _ in
            if (selected["efforts"] as? [String])?.contains(effort) != true { effort = "" }
        }
        .onAppear {
            let current = store.transcript.model.string("model_id")
            model = store.models.contains { $0.string("model_id") == current } ? current : (store.models.first?.string("model_id") ?? "")
            effort = store.transcript.model.string("effort")
        }
    }
}

struct ReviewSheet: View {
    let store: KrakenStore
    let review: SkillReview
    @Environment(\.dismiss) private var dismiss
    @State private var choices: [Int: String] = [:]

    var body: some View {
        NavigationStack {
            Form {
                ForEach(review.skills, id: \.skillID) { skill in
                    let id = skill.skillID
                    Section(skill.string("name")) {
                        if let notes = skill["connections"] as? [String], !notes.isEmpty {
                            Text(notes.joined(separator: "\n\n"))
                        }
                        Picker("Decision", selection: Binding(get: { choices[id] ?? "" }, set: { choices[id] = $0 })) {
                            Text("Choose…").tag("")
                            Text("Allow once").tag("allow_once")
                            if skill.flag("can_remember") { Text("Remember this version").tag("remember") }
                            Text("Skip").tag("skip")
                        }
                    }
                }
            }
            .navigationTitle("Review skills")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send") {
                        Task { await store.run { try await store.submitReview(review, choices: choices) } }
                    }.disabled(store.busy || review.skills.contains { choices[$0.skillID, default: ""].isEmpty })
                }
            }
        }
    }
}

struct InteractionSheet: View {
    let store: KrakenStore
    @Environment(\.dismiss) private var dismiss
    @State private var answers: [String: String] = [:]
    @State private var filesystem = false
    @State private var network = false
    @State private var session = false

    private var prompt: Record { store.transcript.interaction }

    var body: some View {
        NavigationStack {
            Form {
                if !prompt.isEmpty {
                    if !prompt.string("details").isEmpty { Text(prompt.string("details")).textSelection(.enabled) }
                    switch prompt.string("type") {
                    case "command":
                        if !prompt.string("command").isEmpty {
                            Text(prompt.string("command")).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                        }
                        if prompt.record("choices")["once"] as? Bool != false {
                            Button("Allow once") { answer(["type": "command", "accepted": true]) }
                        }
                        if prompt.record("choices").flag("session") {
                            Button("Allow for session") { answer(["type": "command_for_session"]) }
                        }
                        Button("Deny", role: .destructive) { answer(["type": "command", "accepted": false]) }
                    case "project_chat":
                        Button("Allow once") { answer(["type": "project_chat", "decision": "allow_once"]) }
                        if prompt.flag("can_allow_for_turn") {
                            Button("Allow for this turn") { answer(["type": "project_chat", "decision": "allow_for_turn"]) }
                        }
                        Button("Deny", role: .destructive) { answer(["type": "project_chat", "decision": "deny"]) }
                    case "permissions":
                        if prompt.flag("filesystem") { Toggle("File access", isOn: $filesystem) }
                        if prompt.flag("network") { Toggle("Network access", isOn: $network) }
                        if prompt.flag("can_allow_for_session") { Toggle("For this session", isOn: $session) }
                        Button("Allow selected") {
                            answer(["type": "permissions", "filesystem": filesystem && prompt.flag("filesystem"),
                                    "network": network && prompt.flag("network"),
                                    "scope": session && prompt.flag("can_allow_for_session") ? "session" : "turn"])
                        }.disabled(!filesystem && !network)
                        Button("Deny", role: .destructive) {
                            answer(["type": "permissions", "filesystem": false, "network": false])
                        }
                    case "questions": questions
                    case "mcp_elicitation":
                        let request = prompt["request"] as? UInt64
                        let chatID = store.selected?.id
                        let interactionID = prompt.string("interaction_id")
                        MCPRequestControls(details: prompt.record("prompt")) { response in
                            answer(["type": "mcp_elicitation", "response": response],
                                   request: request, interactionID: interactionID, chatID: chatID)
                        }
                    default: Text("Open the desktop app to review this request.")
                    }
                } else if let approval = store.transcript.approvals.first {
                    Text(approval.string("summary")).textSelection(.enabled)
                    if !approval.string("command").isEmpty {
                        Text(approval.string("command")).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                    }
                    Button("Approve") { legacy(approval, "approve") }
                    Button("Deny", role: .destructive) { legacy(approval, "deny") }
                } else {
                    Text("This request is closed.").foregroundStyle(.secondary)
                }
            }
            .disabled(store.busy || !store.canEdit)
            .navigationTitle("Review request")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        }
    }

    private var questions: some View {
        let questions = prompt.rows("questions")
        return Group {
            ForEach(questions, id: \.frontendID) { question in
                let id = question.string("id")
                let options = question.rows("options")
                let value = Binding(get: { answers[id, default: ""] }, set: { answers[id] = $0 })
                Section(question.string("header")) {
                    Text(question.string("question"))
                    if options.isEmpty || question.flag("other") {
                        if question.flag("secret") { SecureField("Answer", text: value) }
                        else { TextField("Answer", text: value) }
                    }
                    ForEach(options, id: \.optionLabel) { option in
                        Button {
                            answers[id] = option.string("label")
                        } label: {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(option.string("label"))
                                    Text(option.string("description")).font(.footnote).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if answers[id] == option.string("label") { Image(systemName: "checkmark") }
                            }
                        }
                    }
                }
            }
            Button("Submit answers") {
                answer(["type": "questions", "answers": questions.map { [$0.string("id"), answers[$0.string("id"), default: ""]] }])
            }.disabled(questions.contains {
                let value = answers[$0.string("id"), default: ""]
                return value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || value.utf8.count > 4096
            })
            Button("Cancel request", role: .destructive) { answer(["type": "questions", "answers": []]) }
        }
    }

    private func answer(_ decision: Record) {
        answer(decision, request: prompt["request"] as? UInt64,
               interactionID: prompt.string("interaction_id"), chatID: store.selected?.id)
    }

    private func answer(_ decision: Record, request: UInt64?, interactionID: String, chatID: String?) {
        guard let request, let chatID, !interactionID.isEmpty else { return }
        Task { await store.run {
            guard store.selected?.id == chatID,
                  (store.transcript.interaction["request"] as? UInt64) == request,
                  store.transcript.interaction.string("interaction_id") == interactionID else { throw KrakenFailure.stale }
            _ = try await store.action(["type": "answer_native_interaction", "request": request,
                                        "interaction_id": interactionID, "decision": decision], replaySafe: true)
            dismiss()
        } }
    }

    private func legacy(_ approval: Record, _ decision: String) {
        Task { await store.run {
            _ = try await store.action(["type": "answer_approval", "approval_id": approval.string("approval_id"), "decision": decision], replaySafe: true)
            dismiss()
        } }
    }
}

private struct MCPRequestControls: View {
    let details: Record
    let respond: (Record) -> Void

    var body: some View {
        let approval = details.record("tool_approval")
        Text(details.string("message")).textSelection(.enabled)
        if !approval.isEmpty {
            let connector = approval.string("connector")
            LabeledContent("Requested by", value: connector.isEmpty ? details.string("server") : connector)
            LabeledContent("Tool", value: approval.string("tool"))
            if !approval.string("arguments").isEmpty {
                LabeledContent("Arguments") {
                    Text(approval.string("arguments"))
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                }
            }
            Button("Allow once") { respond(["action": "accept", "content": NSNull()]) }
            if approval.flag("can_allow_for_session") {
                Button("Allow for this session") { respond(["action": "allow_for_session"]) }
            }
        } else if details.string("mode") == "form" {
            MCPFields(details: details) { content in
                respond(["action": "accept", "content": content])
            }
        } else if !details.string("url").isEmpty {
            Text(details.string("url")).textSelection(.enabled)
            Text("Open the desktop app to continue with this link.").foregroundStyle(.secondary)
        }
        Button("Decline", role: .destructive) { respond(["action": "decline"]) }
        Button("Cancel request") { respond(["action": "cancel"]) }
    }
}

private struct MCPFields: View {
    let details: Record
    let submit: (Record) -> Void
    @State private var values: Record = [:]

    var body: some View {
        let fields = details.rows("fields")
        ForEach(fields, id: \.fieldName) { field in
            let name = field.fieldName
            let label = field.string("title").isEmpty ? name : field.string("title")
            let options = field.rows("options")
            switch field.string("kind") {
            case "text", "number":
                TextField(label, text: Binding(get: {
                    if let text = values[name] as? String { return text }
                    return (values[name] as? NSNumber)?.stringValue ?? ""
                }, set: { values[name] = $0 }))
                .keyboardType(field.string("kind") == "number" ? .numbersAndPunctuation : .default)
            case "boolean":
                Picker(label, selection: Binding(get: {
                    guard let value = values[name] as? Bool else { return 0 }
                    return value ? 1 : 2
                }, set: { value in
                    values[name] = value == 0 ? nil : value == 1
                })) {
                    Text("Choose…").tag(0)
                    Text("Yes").tag(1)
                    Text("No").tag(2)
                }
            case "choice":
                Picker(label, selection: Binding(get: {
                    options.firstIndex(where: { equal($0["value"], values[name]) }) ?? -1
                }, set: { values[name] = $0 < 0 ? nil : options[$0]["value"] })) {
                    Text("Choose…").tag(-1)
                    ForEach(Array(options.enumerated()), id: \.offset) { index, option in
                        Text(option.string("title")).tag(index)
                    }
                }
            case "multi_choice":
                Section(label) {
                    ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                        if let value = option["value"] {
                            Toggle(option.string("title"), isOn: Binding(get: {
                                (values[name] as? [Any] ?? []).contains { equal($0, value) }
                            }, set: { selected in
                                var entries = values[name] as? [Any] ?? []
                                if selected { entries.append(value) }
                                else { entries.removeAll { equal($0, value) } }
                                values[name] = entries
                            }))
                        }
                    }
                }
            default: Text(label)
            }
        }
        Button("Submit") {
            var content = values
            for field in fields {
                let name = field.fieldName
                if field.string("kind") == "number", let text = values[name] as? String {
                    content[name] = Double(text).flatMap { $0.isFinite ? $0 : nil }
                }
            }
            submit(content)
        }.disabled(fields.contains { field in
            let value = values[field.fieldName]
            if field.string("kind") == "number", let text = value as? String {
                if text.isEmpty { return field.flag("required") }
                return Double(text)?.isFinite != true
            }
            if let text = value as? String, text.isEmpty, field.flag("required") { return true }
            return field.flag("required") && value == nil
        })
        .onAppear {
            for field in fields { values[field.fieldName] = field["default"] }
        }
    }

    private func equal(_ lhs: Any?, _ rhs: Any?) -> Bool {
        guard let lhs = lhs as? NSObject, let rhs = rhs as? NSObject else { return false }
        return lhs == rhs
    }
}

private extension Dictionary where Key == String, Value == Any {
    var modelID: String { string("model_id") }
    var skillID: Int { self["id"] as? Int ?? -1 }
    var frontendID: String { string("id") }
    var fieldName: String { string("name") }
    var optionLabel: String { string("label") }
}
