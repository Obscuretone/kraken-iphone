import AVFoundation
import LocalAuthentication
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

@main
struct KrakenApp: App {
    @State private var store = KrakenStore()
    @State private var path: [Chat] = []
    @AppStorage("app-lock-enabled") private var appLockEnabled = false
    @State private var appLock = AppLockAccess.locked
    @State private var authentication: LAContext?
    @State private var lockError: String?
    @State private var privacyCover: UIView?
    @Environment(\.scenePhase) private var scene

    private var needsUnlock: Bool { appLockEnabled && appLock != .unlocked }

    var body: some Scene {
        WindowGroup {
            Group {
                if needsUnlock {
                    AppLockScreen(error: lockError, authenticating: authentication != nil) {
                        authenticate()
                    }
                } else {
                    KrakenHome(store: store, path: $path, appLockEnabled: appLockEnabled, changeAppLock: changeAppLock)
                }
            }
            .tint(.krakenAccent)
            .onChange(of: scene, initial: true) { _, phase in
                if phase == .background {
                    appLock = .locked
                    authentication?.invalidate()
                    authentication = nil
                    lockError = nil
                }
                store.sceneActive(phase != .background && !needsUnlock)
                if phase == .active && appLockEnabled && appLock.beginAutomaticUnlock() {
                    authenticate()
                }
            }
            .onChange(of: needsUnlock) { _, locked in
                store.sceneActive(scene != .background && !locked)
            }
            .onChange(of: store.signedIn) { _, signedIn in
                if !signedIn { path = [] }
            }
            .onChange(of: store.awaitingApproval) { _, pending in
                if pending { path = [] }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIScene.willDeactivateNotification)) { note in
                guard appLockEnabled, privacyCover == nil,
                      let window = (note.object as? UIWindowScene)?.keyWindow else { return }
                // Cover presented sheets as well as the navigation stack in the app switcher.
                let cover = UIView(frame: window.bounds)
                cover.backgroundColor = .systemGroupedBackground
                cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                window.addSubview(cover)
                privacyCover = cover
            }
            .onReceive(NotificationCenter.default.publisher(for: UIScene.didActivateNotification)) { _ in
                privacyCover?.removeFromSuperview()
                privacyCover = nil
            }
        }
    }

    private func changeAppLock() {
        if appLockEnabled {
            appLockEnabled = false
        } else {
            authenticate(enabling: true)
        }
    }

    private func authenticate(enabling: Bool = false) {
        guard authentication == nil else { return }
        let context = LAContext()
        authentication = context
        lockError = nil
        Task { @MainActor in
            defer { if authentication === context { authentication = nil } }
            do {
                let reason = enabling ? "Turn on App Lock for Kraken." : "Unlock Kraken."
                guard try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason),
                      authentication === context else { return }
                appLock = .unlocked
                if enabling { appLockEnabled = true }
            } catch {
                guard authentication === context else { return }
                switch (error as? LAError)?.code {
                case .userCancel, .systemCancel, .appCancel:
                    break
                default:
                    if enabling { store.error = error.localizedDescription }
                    else { lockError = error.localizedDescription }
                }
            }
        }
    }
}

enum AppLockAccess {
    case locked, attempted, unlocked

    mutating func beginAutomaticUnlock() -> Bool {
        guard self == .locked else { return false }
        self = .attempted
        return true
    }
}

struct AppLockScreen: View {
    let error: String?
    let authenticating: Bool
    let unlock: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.fill")
                .font(.system(size: 34))
                .foregroundStyle(Color.krakenAccent)
                .accessibilityHidden(true)
            Text("Kraken is locked").font(.title2.bold()).accessibilityAddTraits(.isHeader)
            if let error { Text(error).foregroundStyle(.secondary).multilineTextAlignment(.center) }
            Button(action: unlock) {
                Label("Unlock Kraken", systemImage: "faceid")
                    .padding(.horizontal, 8)
            }
            .krakenPrimaryButton()
            .disabled(authenticating)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.krakenBackground.ignoresSafeArea())
    }
}

extension Color {
    static let krakenAccent = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.77, green: 0.67, blue: 1, alpha: 1)
            : UIColor(red: 0.36, green: 0.22, blue: 0.69, alpha: 1)
    })
    static let krakenSurface = Color(uiColor: .secondarySystemGroupedBackground)
    static let krakenBackground = Color(uiColor: .systemGroupedBackground)
}

private extension View {
    @ViewBuilder
    func krakenPrimaryButton() -> some View {
        if #available(iOS 26, macCatalyst 26, *) {
            buttonStyle(.glassProminent)
        } else {
            buttonStyle(.borderedProminent)
        }
    }

    @ViewBuilder
    func krakenScrollButton() -> some View {
        if #available(iOS 26, macCatalyst 26, *) {
            buttonStyle(.glass)
        } else {
            buttonStyle(.bordered)
                .background(.regularMaterial, in: .capsule(style: .continuous))
        }
    }

    @ViewBuilder
    func krakenComposerSurface() -> some View {
        if #available(iOS 26, macCatalyst 26, *) {
            glassEffect(.regular, in: .rect(cornerRadius: 24))
                .padding(.horizontal, 10)
                .padding(.bottom, 6)
        } else {
            background(.regularMaterial)
        }
    }
}

struct KrakenHome: View {
    @Bindable var store: KrakenStore
    @Binding var path: [Chat]
    let appLockEnabled: Bool
    let changeAppLock: () -> Void
    @State private var showingID = false

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if store.awaitingApproval { deviceApproval }
                else if store.signedIn { catalog }
                else { signIn }
            }
            .navigationTitle(store.signedIn && !store.awaitingApproval ? "Chats" : "Kraken")
            .navigationDestination(for: Chat.self) { chat in
                ChatScreen(store: store, chat: chat)
            }
            .toolbar {
                if store.signedIn {
                    ToolbarItem(placement: .topBarLeading) {
                        Menu {
                            Button { showingID = true } label: {
                                Label("Device ID", systemImage: "iphone")
                            }.disabled(store.deviceID == nil)
                            Button(action: changeAppLock) {
                                Label(appLockEnabled ? "Turn Off App Lock" : "Turn On App Lock", systemImage: "faceid")
                            }
                            Button("Sign out", role: .destructive) { Task { await store.signOut() } }
                        } label: {
                            Label("Account", systemImage: "person.crop.circle")
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Picker("Runs on", selection: $store.newChatWorkspace) {
                                ForEach(store.projects) { project in
                                    Text(project.title).tag(Optional(project))
                                }
                            }
                            Button("Codex") { create("openai") }
                            Button("Claude") { create("anthropic") }
                        } label: {
                            Label("New chat", systemImage: "square.and.pencil")
                        }
                        .disabled(store.newChatWorkspace == nil || !store.connected || store.busy)
                    }
                }
            }
        }
        .sheet(isPresented: $showingID) {
            VStack(alignment: .leading, spacing: 16) {
                Text("This iPhone").font(.title2.bold())
                deviceLabel
                Text("Match this ID to the device list on your gateway. If you lose this iPhone, disown its ID there.")
                Button("Done") { showingID = false }
            }.padding(24).presentationDetents([.medium, .large])
        }
        .onChange(of: store.signedIn) { _, signedIn in if !signedIn { showingID = false } }
        .alert("Kraken", isPresented: Binding(get: { store.error != nil }, set: { if !$0 { store.error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(store.error ?? "")
        }
    }

    private var deviceLabel: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(store.address).font(.subheadline).foregroundStyle(.secondary)
            Text(store.deviceID ?? "").font(.system(.body, design: .monospaced))
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var deviceApproval: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Image(systemName: "iphone.and.arrow.forward").font(.largeTitle)
                Text("Approve this iPhone").font(.title.bold())
                Text("On your trusted gateway, use kraken-link approve with the full device ID below and a name you’ll recognize.")
                deviceLabel.padding(16).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.krakenSurface, in: .rect(cornerRadius: 12))
                Text("Check the address and every character before you approve. Only approve a device in your hands.")
                    .font(.subheadline).foregroundStyle(.secondary)
                Button { store.checkApproval() } label: {
                    Text("Check again").frame(maxWidth: .infinity).padding(.vertical, 7)
                }.krakenPrimaryButton()
                Button("Sign out") { Task { await store.signOut() } }
            }.frame(maxWidth: 460).padding(24).frame(maxWidth: .infinity)
        }.background(Color.krakenBackground)
    }

    private var signIn: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 12) {
                    Image("KrakenMark").resizable().scaledToFit().frame(width: 76, height: 76)
                        .clipShape(.rect(cornerRadius: 19))
                        .accessibilityHidden(true)
                    Text("Your chats, on iPhone.").font(.largeTitle.weight(.bold))
                    Text("Connect to your Kraken workspace with your ntka passkey.")
                        .foregroundStyle(.secondary)
                }
                if let origin = store.revokedOrigin {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("Device access removed", systemImage: "lock.fill").font(.headline)
                        Text("The owner disconnected this iPhone from " + origin.absoluteString + ". A new ID needs approval on the gateway.")
                        Button("Get a new device ID") {
                            Task { await store.run { try store.requestNewApproval() } }
                        }
                    }.padding(16).background(Color.krakenSurface, in: .rect(cornerRadius: 12))
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("Gateway address").font(.subheadline.weight(.semibold))
                    TextField("https://kraken.example.test", text: $store.address)
                        .textContentType(.URL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .padding(14)
                        .background(Color.krakenSurface, in: .rect(cornerRadius: 12))
                }
                Button {
                    Task { await store.run { try await store.signIn() } }
                } label: {
                    Label(store.busy ? "Signing in…" : "Sign in with ntka", systemImage: "key.fill")
                        .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 7)
                }
                .krakenPrimaryButton().disabled(store.busy)
            }
            .frame(maxWidth: 460)
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .background(Color.krakenBackground)
    }

    private var catalog: some View {
        List {
            Section {
                Label(store.status, systemImage: store.connected ? "checkmark.circle.fill" : "arrow.trianglehead.clockwise.rotate.90")
                    .font(.footnote).foregroundStyle(.secondary)
                if store.catalogIncomplete {
                    Text("Some workspaces are unavailable").font(.footnote).foregroundStyle(.secondary)
                }
            }
            if !store.projects.isEmpty {
                Section("Conversations") {
                    if store.chats.isEmpty { Text("No saved chats").foregroundStyle(.secondary) }
                    ForEach(store.chats) { chat in
                        NavigationLink(value: chat) {
                            VStack(alignment: .leading) {
                                Label(chat.title, systemImage: "bubble.left").lineLimit(2)
                                if store.projects.count > 1, let workspace = store.projects.first(where: { $0.id == chat.project }) {
                                    Text(workspace.title).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }.disabled(store.busy)
                    }
                    if store.hasMoreChats {
                        Button("Load more chats") {
                            Task { await store.run { try await store.listChats(more: true) } }
                        }.disabled(!store.connected || store.busy)
                    }
                }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .listSectionSpacing(.compact)
        .refreshable {
            if store.connected {
                await store.run { try await store.listChats() }
            }
        }

    }

    private func create(_ vendor: String) {
        Task {
            await store.run {
                let chat = try await store.create(vendor: vendor)
                path.append(chat)
            }
        }
    }
}

struct ChatScreen: View {
    @Bindable var store: KrakenStore
    let chat: Chat
    @State private var importing = false
    @State private var fileChatID: String?
    @State private var showingPhotos = false
    @State private var photoChatID: String?
    @State private var pickedPhotos: [PhotosPickerItem] = []
    @State private var showingCamera = false
    @State private var cameraChatID: String?
    @State private var modelPicker = false
    @State private var movePicker = false
    @State private var following = true
    @State private var promptPresented = false

    var body: some View {
        transcript
            .background(Color.krakenBackground)
            .navigationTitle(current && !store.transcript.chat.string("title").isEmpty ? store.transcript.chat.string("title") : chat.title)
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom, spacing: 0) { footer }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { chatMenu }
            }
            .task(id: chat.id) {
                if store.connected, store.synchronizedChatID != routeID {
                    await store.run { try await store.openChat(chat) }
                }
            }
            .task(id: "\(store.connected):\(store.transcript.stream)") {
                if store.connected && current { await store.fillRecentHistory(for: routeID) }
            }
            .onChange(of: store.connected) { _, connected in
                if connected, store.synchronizedChatID != routeID {
                    Task { await store.run { try await store.openChat(chat) } }
                }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                guard let id = fileChatID else { return }
                fileChatID = nil
                Task { await store.run { try store.addFiles(result.get(), chatID: id) } }
            }
            .photosPicker(isPresented: $showingPhotos, selection: $pickedPhotos,
                          maxSelectionCount: max(1, Attachment.countLimit - store.attachments[routeID, default: []].count),
                          selectionBehavior: .ordered, matching: .images)
            .task(id: pickedPhotos) {
                let selection = pickedPhotos
                guard !selection.isEmpty, let id = photoChatID else { return }
                photoChatID = nil
                await store.run {
                    var photos: [Attachment] = []
                    for item in selection {
                        guard let photo = try await item.loadTransferable(type: PickedPhoto.self) else {
                            throw KrakenFailure("Kraken could not open the selected photo.")
                        }
                        try Task.checkCancellation()
                        photos.append(photo.attachment)
                    }
                    try store.addPhotos(photos, chatID: id)
                }
                if pickedPhotos == selection { pickedPhotos = [] }
            }
            .fullScreenCover(isPresented: $showingCamera) {
                AttachmentCamera { image in
                    showingCamera = false
                    let id = cameraChatID
                    cameraChatID = nil
                    guard let image, let id else { return }
                    Task {
                        await store.run {
                            try store.addPhotos([PickedPhoto.capture(image)], chatID: id)
                        }
                    }
                }.ignoresSafeArea()
            }
            .sheet(isPresented: $modelPicker) {
                ModelPicker(store: store)
            }
            .sheet(isPresented: $movePicker) {
                ChatMoveSheet(store: store, chat: chat)
            }
            .sheet(isPresented: $promptPresented) {
                InteractionSheet(store: store)
                    .id(store.transcript.interaction.string("interaction_id"))
            }
            .sheet(item: Binding(get: { store.skillReview }, set: { value in
                if value == nil { Task { await store.cancelReview() } }
            })) { review in
                ReviewSheet(store: store, review: review)
            }
    }

    private var current: Bool { store.isViewing(chat) }
    private var routeID: String { current ? store.selected?.id ?? chat.id : chat.id }
    private var running: Bool { store.transcript.turn.string("status") == "running" }
    private var editable: Bool { current && store.canEdit && !store.busy }
    private var canCompose: Bool {
        editable && store.transcript.interaction.isEmpty &&
        !store.drafts[routeID, default: ""].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var transcript: some View {
        ScrollViewReader { scroller in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 15) {
                    if current {
                        if store.transcript.hasEarlier {
                            Button("Load earlier messages") {
                                Task { await store.run { try await store.older() } }
                            }
                            .disabled(store.busy || !store.connected)
                            .task(id: store.transcript.needsRecentHistory) {
                                if store.connected && !store.transcript.needsRecentHistory {
                                    try? await store.older()
                                }
                            }
                        }
                        if store.transcript.allItems.isEmpty && !store.opening {
                            ContentUnavailableView("Start a conversation", systemImage: "bubble.left", description: Text("Send a message to this chat."))
                        }
                        ForEach(store.transcript.displayRows) { row in
                            MessageRow(row: row)
                        }
                        if !store.transcript.plan.isEmpty {
                            DisclosureGroup("Plan") {
                                Text(store.transcript.plan).textSelection(.enabled)
                            }
                        }
                        if !store.goal.isEmpty {
                            DisclosureGroup("Goal · \(store.goal.string("status"))") {
                                Text(store.goal.string("objective")).textSelection(.enabled)
                                if !store.goal.string("revision").isEmpty {
                                    HStack {
                                        Button("Pause") { goal("pause") }
                                        if !store.goal.string("turn_id").isEmpty {
                                            Button("Stop", role: .destructive) { goal("stop") }
                                        }
                                    }.buttonStyle(.bordered).disabled(!editable)
                                }
                            }
                        }
                        if !store.transcript.queue.isEmpty {
                            DisclosureGroup("Queued messages") {
                                ForEach(store.transcript.queue, id: \.queueID) { item in
                                    Text(item.string("preview")).font(.callout)
                                }
                            }
                        }
                    } else {
                        ProgressView(store.connected ? "Opening chat…" : store.status)
                            .frame(maxWidth: .infinity).padding(.top, 70)
                    }
                    Color.clear.frame(height: 1).id("latest")
                        .onAppear { following = true }
                        .onDisappear { following = false }
                }
                .frame(maxWidth: 720)
                .padding(16)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: store.transcript.sequence, initial: true) { _, _ in
                if following { scroller.scrollTo("latest", anchor: .bottom) }
            }
            .overlay(alignment: .bottomTrailing) {
                if !following && current {
                    Button { withAnimation { scroller.scrollTo("latest", anchor: .bottom) } } label: {
                        Label("Latest message", systemImage: "arrow.down")
                            .labelStyle(.iconOnly).padding(10)
                    }.krakenScrollButton().padding(14)
                }
            }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !store.connected {
                Label(store.status, systemImage: "wifi.slash").font(.footnote).foregroundStyle(.secondary)
            } else if !store.opening && store.synchronizedChatID != routeID {
                Button("Retry opening chat") { Task { await store.run { try await store.openChat(chat) } } }
            } else if current && !store.opening && store.transcript.chat.flag("read_only") {
                let status = switch store.transcript.chat.record("execution").string("state") {
                case "released": "Chat moved to another installation"
                case "pending_publication": "Finishing chat transfer…"
                default: "Execution unavailable for this chat"
                }
                Label(status, systemImage: "pause.circle").font(.footnote).foregroundStyle(.secondary)
            }
            if current && store.operationNeedsReview {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Kraken couldn’t confirm an earlier action. Check the transcript or the owner before retrying.")
                        .font(.footnote)
                    Button("I checked the outcome") { store.acknowledgeUnknownOperations() }
                }
            } else if current && store.operationAwaitingReceipt {
                Button("Check earlier action") { Task { await store.reconcileOperations() } }
                    .disabled(!store.connected || store.opening)
            }
            if current && store.canEdit {
                if !store.transcript.interaction.isEmpty || !store.transcript.approvals.isEmpty {
                    Button {
                        promptPresented = true
                    } label: {
                        Label("Review request", systemImage: "exclamationmark.shield")
                    }.krakenPrimaryButton().disabled(!editable)
                }
                if !running && !store.transcript.turn.string("message").isEmpty {
                    Text(store.transcript.turn.string("message")).font(.footnote)
                }
            }
            if current {
                if let files = store.attachments[routeID], !files.isEmpty {
                    ScrollView(.horizontal) {
                        HStack {
                            ForEach(files) { file in
                                Button {
                                    store.attachments[routeID]?.removeAll { $0.id == file.id }
                                } label: {
                                    Label(file.name, systemImage: "xmark.circle.fill").lineLimit(1)
                                }
                                .accessibilityLabel("Remove \(file.name)")
                                .buttonStyle(.bordered).disabled(store.busy)
                            }
                        }
                    }.scrollIndicators(.hidden)
                }
                HStack(alignment: .bottom, spacing: 8) {
                    Menu {
                        Button("Photos", systemImage: "photo.on.rectangle") {
                            photoChatID = routeID
                            showingPhotos = true
                        }
                        Button("Files", systemImage: "folder") {
                            fileChatID = routeID
                            importing = true
                        }
                        Button("Camera", systemImage: "camera", action: openCamera)
                    } label: {
                        Image(systemName: "paperclip").frame(width: 38, height: 38)
                    }.accessibilityLabel("Attach")
                        .disabled(store.busy || store.attachments[routeID, default: []].count >= Attachment.countLimit)
                    let draft = Binding(
                        get: { store.drafts[routeID, default: ""] },
                        set: { store.drafts[routeID] = $0 }
                    )
                    // Size the field from the draft so the footer grows only with its text.
                    Text(verbatim: draft.wrappedValue + "\u{200B}")
                        .lineLimit(1...5)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .hidden()
                        .accessibilityHidden(true)
                        .overlay {
                            TextField("Message Kraken", text: draft, axis: .vertical)
                                .lineLimit(1...5)
                                .disabled(store.busy || store.skillReview != nil)
                        }
                        .padding(10)
                        .background(Color.krakenBackground, in: .rect(cornerRadius: 14))
                    if !running {
                        Button { send("send") } label: {
                            Image(systemName: "arrow.up.circle.fill").font(.system(size: 34))
                                .frame(width: 38, height: 38)
                        }.accessibilityLabel("Send message").disabled(!canCompose)
                    }
                }
                if running && store.canEdit {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small).accessibilityLabel("Running")
                        let turnID = store.transcript.turn.string("turn_id")
                        let chatID = routeID
                        let stopping = store.stoppingTurn == turnID
                        Button(stopping ? "Stopping…" : "Stop", role: .destructive) {
                            Task { await store.stop(chatID: chatID, turnID: turnID) }
                        }.buttonStyle(.bordered).disabled(stopping)
                        Spacer(minLength: 0)
                        Button("Steer") { send("steer") }
                            .buttonStyle(.bordered).disabled(!canCompose)
                            .accessibilityHint("Send this message to steer the current turn")
                        Button("Queue") { send("queue") }
                            .krakenPrimaryButton().disabled(!canCompose)
                            .accessibilityHint("Send this message after the current turn")
                    }.controlSize(.large)
                }
            }
        }
        .frame(maxWidth: 720)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity)
        .krakenComposerSurface()
    }

    private var chatMenu: some View {
        Menu {
            Button("Model settings", systemImage: "slider.horizontal.3") {
                Task { await store.run { try await store.readModels(); modelPicker = true } }
            }.disabled(!editable || running)
            if store.selected?.id.hasPrefix("native:") == true {
                Button("Move chat", systemImage: "arrow.left.arrow.right") { movePicker = true }
                    .disabled(!store.connected || store.opening || store.busy || running)
            }
        } label: {
            Label("Chat settings", systemImage: "ellipsis.circle")
        }.disabled(!current)
    }

    private func goal(_ kind: String) {
        var change: Record = ["type": kind, "revision": store.goal.string("revision")]
        if kind == "stop" { change["turn_id"] = store.goal.string("turn_id") }
        Task { await store.run { _ = try await store.action(["type": "change_goal", "change": change]) } }
    }

    private func send(_ kind: String) {
        Task { await store.run { try await store.send(kind) } }
    }

    private func openCamera() {
        let id = routeID
        Task {
            await store.run {
                guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
                    throw KrakenFailure("The camera is unavailable.")
                }
                guard await AVCaptureDevice.requestAccess(for: .video) else {
                    throw KrakenFailure("Allow camera access for Kraken in Settings to take a photo.")
                }
                if current && routeID == id {
                    cameraChatID = id
                    showingCamera = true
                }
            }
        }
    }
}

private struct ChatMoveSheet: View {
    let store: KrakenStore
    let chat: Chat
    @Environment(\.dismiss) private var dismiss
    @State private var destinations: [Workspace] = []
    @State private var review: Record = [:]
    @State private var working = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                if working { ProgressView() }
                if let error {
                    Section {
                        Text(error).foregroundStyle(.secondary)
                        Button("Reload move") { Task { await load() } }
                    }
                }
                if review.isEmpty {
                    Section("Execution machine") {
                        if destinations.isEmpty && !working && error == nil {
                            Text("No linked execution machine is available.").foregroundStyle(.secondary)
                        }
                        ForEach(destinations) { destination in
                            Button(destination.title) {
                                Task {
                                    await perform {
                                        let reply = try await store.chatMove("review_chat_move", values: [
                                            "destination_project_id": destination.id
                                        ])
                                        review = reply.record("review")
                                    }
                                }
                            }
                        }
                    }
                } else {
                    Section(review.string("title")) {
                        LabeledContent("From", value: review.string("source"))
                        LabeledContent("To", value: review.string("destination"))
                        LabeledContent("Checkpoints", value: "\(review["checkpoints"] ?? 0)")
                        LabeledContent("Images", value: "\(review["images"] ?? 0)")
                        LabeledContent("Transfer size", value: "\(review["bytes"] ?? 0) bytes")
                    }
                    Section {
                        Button(review.flag("confirmed") ? "Finish Move" : "Confirm Move") {
                            Task {
                                await perform {
                                    try await store.confirmChatMove(review, from: chat)
                                    dismiss()
                                }
                            }
                        }
                        if !review.flag("confirmed") {
                            Button("Cancel Move", role: .destructive) {
                                Task {
                                    await perform {
                                        _ = try await store.chatMove("cancel_chat_move", values: [
                                            "review_id": review.string("review_id")
                                        ])
                                        review = [:]
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .disabled(working)
            .navigationTitle("Move chat")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }.disabled(working)
                }
            }
        }
        .interactiveDismissDisabled(working)
        .task { await load() }
    }

    private func load() async {
        await perform {
            let reply = try await store.chatMove("list_chat_move_targets")
            destinations = reply.rows("projects").map(Workspace.init)
            review = reply.record("pending")
        }
    }

    private func perform(_ operation: () async throws -> Void) async {
        guard !working else { return }
        working = true
        error = nil
        defer { working = false }
        do { try await operation() }
        catch { self.error = error.localizedDescription }
    }
}

private extension Dictionary where Key == String, Value == Any {
    var queueID: String { string("queue_id") }
}

struct MessageRow: View {
    let row: TranscriptRow
    @State private var toolExpanded = false
    private var entry: Entry { row.entry }

    var body: some View {
        switch entry.kind {
        case "tool":
            let content = entry.toolContent
            let label = Text(content.name).font(.footnote).foregroundStyle(Color.krakenAccent).lineLimit(1)
            VStack(alignment: .leading, spacing: 6) {
                if content.details.isEmpty && row.results.isEmpty {
                    label
                } else {
                    Button { toolExpanded.toggle() } label: {
                        HStack(spacing: 5) {
                            Image(systemName: toolExpanded ? "chevron.down" : "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .frame(minWidth: 11)
                                .foregroundStyle(Color.krakenAccent)
                                .accessibilityHidden(true)
                            label
                        }
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(toolExpanded ? "Expanded" : "Collapsed")
                    if toolExpanded {
                        VStack(alignment: .leading, spacing: 6) {
                            if !content.details.isEmpty { Text(content.details) }
                            ForEach(row.results) { result in Text(result.text) }
                        }
                        .font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled)
                    }
                }
            }
        case "tool_result", "status":
            DisclosureGroup {
                Text(entry.text)
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } label: {
                Label(entry.kind == "tool_result" ? "Tool result" : "Activity",
                      systemImage: entry.kind == "status" ? "waveform.path" : "terminal")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            .padding(12)
            .background(Color.krakenSurface, in: .rect(cornerRadius: 12))
        case "user":
            Text(entry.text).textSelection(.enabled)
                .padding(.horizontal, 15).padding(.vertical, 11)
                .background(Color.krakenAccent.opacity(0.13), in: .rect(cornerRadius: 17))
                .frame(maxWidth: .infinity, alignment: .trailing)
                .accessibilityLabel("You. \(entry.text)")
        case "assistant" where entry.browserCompletionTitle != nil:
            if let title = entry.browserCompletionTitle {
                Label("Browser · \(title)", systemImage: "checkmark.circle")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.krakenSurface, in: .rect(cornerRadius: 12))
            }
        default:
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(entry.text.components(separatedBy: "```").enumerated()), id: \.offset) { index, block in
                    if index % 2 == 1 {
                        ScrollView(.horizontal) {
                            Text(block).font(.system(.footnote, design: .monospaced)).textSelection(.enabled).padding(12)
                        }.background(Color.krakenSurface, in: .rect(cornerRadius: 10))
                    } else if !block.isEmpty {
                        let formatted = try? AttributedString(markdown: block, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
                        Text(formatted ?? AttributedString(block)).textSelection(.enabled)
                            .environment(\.openURL, OpenURLAction { _ in .discarded })
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
