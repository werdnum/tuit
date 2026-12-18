import Observation
import SwiftUI

/// Targets the iOS app can navigate to from `tuit://` deep links or `https://<server>/...`
/// Universal Links. Web-only routes (settings, queues, feed, task inspect, login/OAuth) return nil.
enum DeepLink: Equatable, Sendable {
    case now(area: String?)
    case capture(area: String?)
    case tasks(areaFilter: BrowseAreaFilter, state: BrowseState?, query: String)
    case task(String)

    static func tasks(area: String?, state: BrowseState?, query: String) -> DeepLink {
        let filter: BrowseAreaFilter = area.flatMap { raw -> BrowseAreaFilter? in
            let normalized = normalizeAreaFilter(raw)
            return normalized.isEmpty ? nil : .only([normalized])
        } ?? .default
        return .tasks(areaFilter: filter, state: state, query: query)
    }

    static func parse(_ url: URL, serverURL: String) -> DeepLink? {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let scheme = comps.scheme?.lowercased() else { return nil }
        let queryItems = comps.queryItems ?? []
        let queryValue: (String) -> String? = { name in
            queryItems.first(where: { $0.name == name })?.value
        }
        let queryValues: (String) -> [String] = { name in
            queryItems.filter { $0.name == name }.compactMap(\.value)
        }
        let area = queryValue("area").flatMap { raw -> String? in
            let normalized = normalizeAreaFilter(raw)
            return normalized.isEmpty ? nil : normalized
        }
        let areaFilter = BrowseAreaFilter.parse(
            areaValues: queryValues("area"),
            includeValues: queryValues("include_area"),
            excludeValues: queryValues("exclude_area")
        )
        let state = queryValue("state").flatMap {
            BrowseState(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        }
        let query = queryValue("q")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if scheme == "tuit" {
            let host = comps.host?.lowercased()
            guard let segments = Self.decodedSegments(comps.percentEncodedPath) else { return nil }
            switch host {
            case "tasks":
                if segments.isEmpty {
                    return .tasks(areaFilter: areaFilter, state: state, query: query)
                }
                if segments.count == 1, Self.isSafeTaskID(segments[0]) {
                    return .task(segments[0])
                }
                return nil
            case "now":
                return segments.isEmpty ? .now(area: area) : nil
            case "capture":
                return segments.isEmpty ? .capture(area: area) : nil
            default:
                return nil
            }
        }

        guard scheme == "https" || scheme == "http",
              let server = URLComponents(string: serverURL),
              let serverScheme = server.scheme?.lowercased(),
              serverScheme == scheme,
              let urlHost = comps.host?.lowercased(),
              let serverHost = server.host?.lowercased(),
              urlHost == serverHost,
              Self.effectivePort(comps, scheme: scheme) == Self.effectivePort(server, scheme: serverScheme),
              let serverSegments = Self.decodedSegments(server.percentEncodedPath),
              let urlSegments = Self.decodedSegments(comps.percentEncodedPath),
              urlSegments.count >= serverSegments.count,
              Array(urlSegments.prefix(serverSegments.count)) == serverSegments
        else { return nil }

        let path = Array(urlSegments.dropFirst(serverSegments.count))
        switch path.count {
        case 0:
            return .now(area: area)
        case 1:
            switch path[0] {
            case "tasks", "search":
                return .tasks(areaFilter: areaFilter, state: state, query: query)
            default:
                return nil
            }
        case 2:
            if path[0] == "tasks", Self.isSafeTaskID(path[1]) {
                return .task(path[1])
            }
            return nil
        default:
            return nil
        }
    }

    private static func decodedSegments(_ percentEncodedPath: String) -> [String]? {
        var result: [String] = []
        for raw in percentEncodedPath.split(separator: "/", omittingEmptySubsequences: true) {
            guard let decoded = String(raw).removingPercentEncoding else { return nil }
            result.append(decoded)
        }
        return result
    }

    private static func isSafeTaskID(_ id: String) -> Bool {
        !id.isEmpty && id != "." && id != ".." && !id.contains("/")
    }

    private static func effectivePort(_ comps: URLComponents, scheme: String) -> Int {
        comps.port ?? (scheme == "https" ? 443 : 80)
    }
}

/// Shared tab and Tasks browse navigation state, so narrowed Now and task area badges
/// can jump straight to Tasks filtered to an area.
@Observable
final class AppNavigation {
    var tab = "now"
    var nowPath: [String] = {
        #if DEBUG
        // For screenshots: `simctl launch` with TUIT_OPEN=<task id>.
        if let id = ProcessInfo.processInfo.environment["TUIT_OPEN"] { return [id] }
        #endif
        return []
    }()
    var nowArea: String? = nil
    /// Bumped when a widget deep link asks to focus the quick-capture field on Now.
    var captureFocusTick = 0
    var tasksPath: [String] = []
    var tasksAreaFilter: BrowseAreaFilter = .default
    /// Single explicit area when browsing one area; nil otherwise.
    var tasksArea: String? { tasksAreaFilter.singleExplicitArea }
    /// Explicit state tapped by the user; nil means active when browsing and all when searching.
    var tasksExplicitState: BrowseState? = nil
    var tasksQuery = ""
    /// Bumped when jumping to Tasks so TasksScreen resets paging and reloads.
    var tasksBrowseTick = 0

    func openNow(area: String? = nil) {
        nowArea = area.flatMap { raw -> String? in
            let normalized = normalizeAreaFilter(raw)
            return normalized.isEmpty ? nil : normalized
        }
        nowPath = []
        tab = "now"
    }

    func openCapture(area: String? = nil) {
        openNow(area: area)
        captureFocusTick += 1
    }

    func browseTasks(area: String?, state: BrowseState? = nil, query: String = "") {
        let filter: BrowseAreaFilter = area.flatMap { raw -> BrowseAreaFilter? in
            let normalized = normalizeAreaFilter(raw)
            return normalized.isEmpty ? nil : .only([normalized])
        } ?? .default
        browseTasks(areaFilter: filter, state: state, query: query)
    }

    func browseTasks(areaFilter: BrowseAreaFilter, state: BrowseState? = nil, query: String = "") {
        tasksAreaFilter = areaFilter
        tasksExplicitState = state
        tasksQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        tasksPath = []
        tasksBrowseTick += 1
        tab = "tasks"
    }

    func openTask(_ id: String, pushInCurrentTab: Bool = false) {
        if pushInCurrentTab {
            if tab == "tasks" {
                if tasksPath.last != id { tasksPath.append(id) }
            } else {
                tab = "now"
                if nowPath.last != id { nowPath.append(id) }
            }
        } else {
            tab = "now"
            nowPath = [id]
        }
    }

    @discardableResult
    func open(url: URL, serverURL: String, pushInCurrentTab: Bool = false) -> Bool {
        guard let link = DeepLink.parse(url, serverURL: serverURL) else { return false }
        apply(link, pushInCurrentTab: pushInCurrentTab)
        return true
    }

    func apply(_ link: DeepLink, pushInCurrentTab: Bool = false) {
        switch link {
        case .now(let area):
            openNow(area: area)
        case .capture(let area):
            openCapture(area: area)
        case .tasks(let areaFilter, let state, let query):
            browseTasks(areaFilter: areaFilter, state: state, query: query)
        case .task(let id):
            openTask(id, pushInCurrentTab: pushInCurrentTab)
        }
    }
}

@main
struct TuitApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var session = Session()
    @State private var navigation = AppNavigation()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(session)
                .environment(navigation)
                .tint(Color("AccentColor"))
        }
    }
}

struct RootView: View {
    @Environment(Session.self) private var session
    @Environment(AppNavigation.self) private var navigation
    @Environment(\.scenePhase) private var phase
    @State private var push = PushRegistration.shared
    @State private var pendingURL: URL?

    private var inAppOpenURL: OpenURLAction {
        OpenURLAction { url in
            navigation.open(url: url, serverURL: session.serverURL, pushInCurrentTab: true)
                ? .handled
                : .systemAction
        }
    }

    var body: some View {
        @Bindable var navigation = navigation
        Group {
            if session.isSignedIn {
                TabView(selection: $navigation.tab) {
                    NavigationStack(path: $navigation.nowPath) { NowScreen() }
                        .environment(\.openURL, inAppOpenURL)
                        .tabItem { Label("Now", systemImage: "sun.max") }
                        .tag("now")
                    NavigationStack(path: $navigation.tasksPath) { TasksScreen() }
                        .environment(\.openURL, inAppOpenURL)
                        .tabItem { Label("Tasks", systemImage: "list.bullet") }
                        .tag("tasks")
                    NavigationStack { SettingsScreen() }
                        .tabItem { Label("Settings", systemImage: "gearshape") }
                        .tag("settings")
                }
                // A tapped notification opens its task.
                .onChange(of: push.openTask, initial: true) { _, id in
                    guard let id else { return }
                    push.openTask = nil
                    navigation.openTask(id)
                }
                .task {
                    push.api = { [session] in session.api }
                    WatchSync.shared.apiProvider = { [session] in session.api }
                    WatchSync.shared.serverURLProvider = { [session] in session.serverURL }
                    WatchSync.shared.timezoneProvider = { [session] in session.me?.timezone }
                    WatchSync.shared.onRemoteMutation = { [session] in session.bumpChangeTick() }
                    WatchSync.shared.activate()
                    await push.refresh()
                }
                // Live updates only while on screen; returning to the app catches up at once.
                .task(id: phase) {
                    if phase == .background {
                        WatchSync.scheduleBackgroundRefresh()
                        return
                    }
                    guard phase == .active else { return }
                    await session.refreshMe()
                    await session.watchChanges()
                }
            } else {
                SignInView()
            }
        }
        // Handles both tuit:// links and https://<host>/... Universal Links.
        .onOpenURL { url in
            if session.isSignedIn {
                navigation.open(url: url, serverURL: session.serverURL)
            } else if url.path != Session.callbackPath {
                pendingURL = url
            }
        }
        .onChange(of: session.isSignedIn) { _, signedIn in
            guard signedIn, let url = pendingURL else { return }
            pendingURL = nil
            navigation.open(url: url, serverURL: session.serverURL)
        }
    }
}

struct SignInView: View {
    @Environment(Session.self) private var session
    @State private var pasting = false
    @State private var token = ""

    var body: some View {
        @Bindable var session = session
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Image(systemName: "circle.circle")
                            .font(.system(size: 44))
                            .foregroundStyle(.tint)
                        Text("Tuit").font(.largeTitle.bold())
                        Text("For things you'll do when you get a round tuit.")
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 8)
                    .listRowBackground(Color.clear)
                }
                Section {
                    TextField("tuit.example.com", text: $session.serverURL)
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Server")
                }
                Section {
                    Button {
                        session.signIn()
                    } label: {
                        HStack {
                            Text("Sign in")
                            Spacer()
                            if session.signingIn { ProgressView() }
                        }
                    }
                    .disabled(session.serverURL.trimmed.isEmpty || session.signingIn)
                } footer: {
                    Text("You'll sign in with your household account in a browser sheet, then confirm.")
                }
                Section {
                    DisclosureGroup("Use a token instead", isExpanded: $pasting) {
                        SecureField("Personal token from Settings → Tokens", text: $token)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button("Sign in with token") {
                            Task { await session.signIn(withToken: token) }
                        }
                        .disabled(token.trimmed.isEmpty || session.serverURL.trimmed.isEmpty)
                    }
                }
                if let error = session.error {
                    Section { Text(error).foregroundStyle(.red) }
                }
            }
        }
    }
}

struct SettingsScreen: View {
    @Environment(Session.self) private var session
    @Environment(\.openURL) private var openURL
    @State private var confirming = false
    @State private var push = PushRegistration.shared

    var body: some View {
        Form {
            Section("Signed in") {
                LabeledContent("As", value: session.me?.user?.name ?? "…")
                LabeledContent("Server", value: URL(string: session.serverURL)?.host() ?? session.serverURL)
            }
            Section {
                Button("Open Tuit on the web") {
                    if let url = URL(string: session.serverURL) { openURL(url) }
                }
                Button("Tokens and connectors") {
                    if let url = URL(string: session.serverURL)?.appending(path: "settings") { openURL(url) }
                }
            } footer: {
                Text("Queues, tokens and agent connectors are managed on the web.")
            }
            Section {
                Toggle("Notify me on this iPhone", isOn: Binding(
                    get: { push.enabled },
                    set: { on in Task { if on { await push.turnOn() } else { await push.turnOff() } } }
                ))
                Button("Choose what to be told about") {
                    if let url = URL(string: session.serverURL)?.appending(path: "settings/notifications") { openURL(url) }
                }
            } header: {
                Text("Notifications")
            } footer: {
                if let problem = push.problem {
                    Text(problem).foregroundStyle(.red)
                } else {
                    Text("Rules and quiet hours apply to all your devices and are set on the web.")
                }
            }
            OfflineChangesSection()
            Section {
                NavigationLink("Areas") {
                    AreaSettingsScreen()
                }
            } footer: {
                Text("Choose which areas are hidden by default for you or for everyone.")
            }
            Section {
                Button("Sign out", role: .destructive) { confirming = true }
            }
        }
        .navigationTitle("Settings")
        .safeAreaInset(edge: .top) { OfflineBanner() }
        .confirmationDialog(session.offlineStore?.pending.isEmpty == false ? "Sign out and discard unsynced changes?" : "Sign out of Tuit on this phone?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Sign out", role: .destructive) {
                Task {
                    // The next person to sign in on this phone mustn't get this one's
                    // notifications, so signing out waits until the server has let go of it.
                    guard await push.turnOff() else { return }
                    await session.signOut()
                }
            }
        }
    }
}

struct AreaSettingsScreen: View {
    @Environment(Session.self) private var session
    @State private var areas: [AreaSetting] = []
    @State private var loaded = false
    @State private var busy = false
    @State private var error: String?

    private enum PersonalChoice: String, Hashable {
        case inherit, show, hide
    }

    var body: some View {
        Form {
            Section {
                Text("Areas hidden by default stay out of Now and start off in the More menu on Tasks. Each area has a household default that you can override just for yourself.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if loaded, areas.isEmpty {
                Section {
                    Text("No areas yet. Tag a task with #area to create one.")
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(areas) { setting in
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("For you").font(.caption).foregroundStyle(.secondary)
                        Picker("For you", selection: personalBinding(for: setting)) {
                            Text("Default (\(setting.householdHidden ? "Hidden" : "Shown"))").tag(PersonalChoice.inherit)
                            Text("Show").tag(PersonalChoice.show)
                            Text("Hide").tag(PersonalChoice.hide)
                        }
                        .pickerStyle(.segmented)
                        .disabled(busy || session.offlineStore?.offline == true)
                    }
                    .padding(.vertical, 2)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Default for everyone").font(.caption).foregroundStyle(.secondary)
                        Picker("Default for everyone", selection: householdBinding(for: setting)) {
                            Text("Show").tag(false)
                            Text("Hide").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .disabled(busy || session.offlineStore?.offline == true)
                    }
                    .padding(.vertical, 2)
                } header: {
                    HStack {
                        Text("#\(setting.area)")
                        Spacer()
                        Text(setting.hiddenByDefault ? "Hidden for you" : "Shown for you")
                            .font(.caption)
                            .textCase(nil)
                    }
                }
            }
        }
        .navigationTitle("Areas")
        .safeAreaInset(edge: .top) { OfflineBanner() }
        .refreshable { await load() }
        .task { await load() }
        .errorBanner($error)
    }

    private func personalBinding(for setting: AreaSetting) -> Binding<PersonalChoice> {
        let current: PersonalChoice = switch setting.userHiddenByDefault {
        case nil: .inherit
        case false: .show
        case true: .hide
        }
        return Binding(
            get: { current },
            set: { next in
                guard next != current else { return }
                let hidden: Bool? = switch next {
                case .inherit: nil
                case .show: false
                case .hide: true
                }
                Task { await save(area: setting.area, hiddenByDefault: hidden, scope: "user") }
            }
        )
    }

    private func householdBinding(for setting: AreaSetting) -> Binding<Bool> {
        Binding(
            get: { setting.householdHidden },
            set: { next in
                guard next != setting.householdHidden else { return }
                Task { await save(area: setting.area, hiddenByDefault: next, scope: "default") }
            }
        )
    }

    private func load() async {
        guard let api = session.api else { return }
        if let data = session.offlineStore?.cached("/areas", query: ["all": "1"]),
           let cached = try? API.decoder.decode(AreaSettingsList.self, from: data) {
            areas = cached.areas
            loaded = true
        }
        do {
            let reply: AreaSettingsList = try await api.get("/areas", query: ["all": "1"])
            areas = reply.areas
            error = nil
            loaded = true
        } catch is CancellationError {
            return
        } catch {
            self.error = session.handle(error)
        }
    }

    private func save(area: String, hiddenByDefault: Bool?, scope: String) async {
        guard let api = session.api else { return }
        busy = true
        defer { busy = false }
        do {
            let reply: AreaSettingReply = try await api.patch(
                "/areas/\(area)",
                SetAreaBody(hiddenByDefault: hiddenByDefault, scope: scope)
            )
            try? session.offlineStore?.recordAreaSetting(reply.area)
            if let i = areas.firstIndex(where: { $0.area == reply.area.area }) {
                areas[i] = reply.area
            } else {
                areas.append(reply.area)
                areas.sort { $0.area < $1.area }
            }
            error = nil
            session.bumpChangeTick()
        } catch {
            self.error = session.handle(error)
        }
    }
}
