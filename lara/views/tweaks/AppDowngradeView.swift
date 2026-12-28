import SwiftUI
import Combine

struct DowngradeAppItem: Identifiable, Hashable {
    let id: String
    let bundleID: String
    let name: String
    let version: String
    let build: String
    let adamID: Int64
    let externalVersionID: Int64
    let bundlePath: String
    let icon: UIImage?

    init(app: LaraDowngradeApp) {
        self.id = app.bundleID
        self.bundleID = app.bundleID
        self.name = app.name
        self.version = app.version
        self.build = app.build
        self.adamID = app.adamID
        self.externalVersionID = app.externalVersionID
        self.bundlePath = app.bundlePath
        self.icon = app.icon
    }

    init(bundleID: String, name: String, version: String = "", build: String = "", adamID: Int64, externalVersionID: Int64 = 0, bundlePath: String = "", icon: UIImage? = nil) {
        self.id = bundleID
        self.bundleID = bundleID
        self.name = name
        self.version = version
        self.build = build
        self.adamID = adamID
        self.externalVersionID = externalVersionID
        self.bundlePath = bundlePath
        self.icon = icon
    }

    static func == (lhs: DowngradeAppItem, rhs: DowngradeAppItem) -> Bool {
        lhs.id == rhs.id && lhs.adamID == rhs.adamID
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(adamID)
    }
}

struct DowngradeVersionItem: Identifiable, Hashable {
    let id: Int64
    let displayVersion: String
    let build: String
    let externalVersionID: Int64
    let size: UInt64
    let date: String

    init(version: LaraDowngradeVersion) {
        self.id = version.externalVersionID
        self.displayVersion = version.displayVersion
        self.build = version.build
        self.externalVersionID = version.externalVersionID
        self.size = version.size
        self.date = version.date
    }

    init(displayVersion: String, externalVersionID: Int64) {
        self.id = externalVersionID
        self.displayVersion = displayVersion
        self.build = ""
        self.externalVersionID = externalVersionID
        self.size = 0
        self.date = ""
    }
}

private func downgradeFormatSize(_ bytes: UInt64) -> String {
    guard bytes > 0 else { return "" }
    return ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
}

struct DowngradeAccountItem: Equatable {
    let appleID: String
    let displayName: String
    let storeFront: String
}

struct AppDowngradeView: View {
    @ObservedObject private var mgr = laramgr.shared
    @State private var apps: [DowngradeAppItem] = []
    @State private var loading = false
    @State private var query = ""
    @State private var errorMsg: String?
    @State private var linkInput = ""
    @State private var resolvingLink = false
    @State private var manualApp: DowngradeAppItem?
    @State private var account: DowngradeAccountItem?
    @State private var appleID = ""
    @State private var password = ""
    @State private var code = ""
    @State private var signingIn = false
    @State private var loginError: String?
    @State private var loginMessage: String?

    private var filteredApps: [DowngradeAppItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return apps }
        let q = trimmed.lowercased()
        return apps.filter {
            $0.name.lowercased().contains(q) ||
            $0.bundleID.lowercased().contains(q) ||
            String($0.adamID).contains(q)
        }
    }

    var body: some View {
        List {
            if !mgr.sbxready {
                Section {
                    PlainAlert(title: "Sandbox Not Ready", icon: "exclamationmark.triangle", text: "Run the sandbox escape first.", color: .red)
                }
            }

            Section {
                if let account {
                    HStack(spacing: 10) {
                        Image(systemName: "person.crop.circle.fill")
                            .font(.title2)
                            .foregroundColor(.accentColor)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(account.displayName.isEmpty ? account.appleID : account.displayName)
                                .font(.headline)
                            Text(account.appleID)
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                            if !account.storeFront.isEmpty {
                                Text("Storefront \(account.storeFront)")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                        }
                        Spacer()
                        Button("Sign Out") {
                            signOut()
                        }
                        .buttonStyle(.borderless)
                        .foregroundColor(.red)
                    }
                } else {
                    TextField("Apple ID", text: $appleID)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.emailAddress)
                    SecureField("Password", text: $password)
                    HStack {
                        TextField("2FA Code (if asked)", text: $code)
                            .keyboardType(.numberPad)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        if signingIn {
                            ProgressView()
                        } else {
                            Button("Sign In") {
                                signIn()
                            }
                            .disabled(appleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || password.isEmpty)
                        }
                    }
                    if let loginMessage {
                        Text(loginMessage)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    if let loginError {
                        Text(loginError)
                            .font(.caption)
                            .foregroundColor(.red)
                    }
                }
            } header: {
                HeaderLabel(text: "Apple Account", icon: "person.crop.circle")
            } footer: {
                Text(account == nil ? "Sign in with the Apple ID that owns the app. If Apple asks for verification, enter the 6-digit code and tap Sign In again." : "Downgrades download the selected version from Apple using this account.")
            }

            Section {
                HStack(spacing: 8) {
                    TextField("App Store link or numeric ID", text: $linkInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    if resolvingLink {
                        ProgressView()
                    } else {
                        Button("Open") {
                            openLink()
                        }
                        .disabled(!mgr.sbxready || linkInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            } header: {
                HeaderLabel(text: "App Store Link or ID", icon: "link")
            } footer: {
                Text("You can also pick an installed app below.")
            }

            if let errorMsg {
                Section {
                    PlainAlert(title: "Error", icon: "exclamationmark.triangle", text: errorMsg, color: .red)
                }
            }

            Section {
                HStack {
                    TextField("Search", text: $query)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button(action: loadApps) {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(!mgr.sbxready || loading)
                }

                if loading {
                    HStack {
                        Text("Loading apps...")
                        Spacer()
                        ProgressView()
                    }
                } else if filteredApps.isEmpty {
                    Text(query.isEmpty ? "No App Store apps found." : "No matches.")
                        .foregroundColor(.secondary)
                } else {
                    ForEach(filteredApps) { app in
                        NavigationLink(destination: AppDowngradeDetailView(app: app)) {
                            AppDowngradeAppRow(app: app)
                        }
                    }
                }
            } header: {
                HeaderLabel(text: "Installed Apps", icon: "app.badge")
            }
        }
        .navigationTitle("App Downgrade")
        .onAppear {
            LaraAppDowngrade.setLogHandler { message in
                DispatchQueue.main.async {
                    laramgr.shared.logmsg("(downgrade) \(message)")
                }
            }
            refreshAccount()
            if mgr.sbxready {
                loadApps()
            }
        }
        .onChange(of: mgr.sbxready) { ready in
            if ready {
                loadApps()
            } else {
                apps = []
                errorMsg = nil
            }
        }
        .sheet(item: $manualApp) { app in
            NavigationStack {
                AppDowngradeDetailView(app: app)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close") {
                                manualApp = nil
                            }
                        }
                    }
            }
        }
    }

    private func refreshAccount() {
        LaraAppDowngrade.currentAccount { account in
            DispatchQueue.main.async {
                self.account = account.map { DowngradeAccountItem(appleID: $0.appleID, displayName: $0.displayName, storeFront: $0.storeFront) }
                if let account = self.account, self.appleID.isEmpty {
                    self.appleID = account.appleID
                }
            }
        }
    }

    private func signIn() {
        let id = appleID.trimmingCharacters(in: .whitespacesAndNewlines)
        let codeValue = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, !password.isEmpty, !signingIn else { return }
        signingIn = true
        loginError = nil
        loginMessage = L("Signing in...")
        LaraAppDowngrade.signIn(withAppleID: id, password: password, code: codeValue, progress: { message in
            DispatchQueue.main.async {
                self.loginMessage = message
            }
        }, completion: { account, error in
            DispatchQueue.main.async {
                self.signingIn = false
                if let account {
                    self.account = DowngradeAccountItem(appleID: account.appleID, displayName: account.displayName, storeFront: account.storeFront)
                    self.password = ""
                    self.code = ""
                    self.loginError = nil
                    self.loginMessage = L("Signed in.")
                } else {
                    self.loginError = error?.localizedDescription ?? L("Sign in failed.")
                    self.loginMessage = nil
                }
            }
        })
    }

    private func signOut() {
        LaraAppDowngrade.signOut()
        account = nil
        loginError = nil
        loginMessage = nil
        code = ""
    }

    private func loadApps() {
        guard mgr.sbxready, !loading else { return }
        loading = true
        errorMsg = nil
        LaraAppDowngrade.loadInstalledApps { list in
            DispatchQueue.main.async {
                apps = list.map { DowngradeAppItem(app: $0) }
                loading = false
            }
        }
    }

    private func openLink() {
        let trimmed = linkInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var adamID: Int64 = 0
        if let direct = Int64(trimmed), direct > 0 {
            adamID = direct
        } else if let range = trimmed.range(of: #"id(\d+)"#, options: .regularExpression) {
            let matched = String(trimmed[range])
            let digits = matched.dropFirst(2)
            if let parsed = Int64(digits), parsed > 0 {
                adamID = parsed
            }
        }
        guard adamID > 0 else {
            errorMsg = L("Enter a valid App Store link or numeric app ID.")
            return
        }
        resolvingLink = true
        errorMsg = nil
        LaraAppDowngrade.lookupAppInfo(forAdamID: adamID) { bundleID, name, error in
            DispatchQueue.main.async {
                resolvingLink = false
                if let bundleID, !bundleID.isEmpty {
                    manualApp = DowngradeAppItem(bundleID: bundleID, name: name ?? bundleID, adamID: adamID)
                } else {
                    errorMsg = error?.localizedDescription ?? L("Could not find this app on the App Store.")
                }
            }
        }
    }
}

struct AppDowngradeAppRow: View {
    let app: DowngradeAppItem

    var body: some View {
        HStack(spacing: 12) {
            if let icon = app.icon {
                Image(uiImage: icon)
                    .resizable()
                    .frame(width: 42, height: 42)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            } else {
                Image(systemName: "app.dashed")
                    .frame(width: 42, height: 42)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(app.name)
                    .font(.headline)
                Text(app.bundleID)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    if !app.version.isEmpty {
                        Text("v\(app.version)")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    if app.adamID > 0 {
                        Text("ID \(app.adamID)")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    } else {
                        Text("App Store ID unknown")
                            .font(.caption2)
                            .foregroundColor(.orange)
                    }
                }
            }
        }
    }
}

final class AppDowngradeDetailModel: ObservableObject {
    @Published var adamID: Int64
    @Published var bundleID: String
    @Published var name: String
    @Published var currentVersion: String
    @Published var currentExternalID: Int64
    @Published var versions: [DowngradeVersionItem] = []
    @Published var loadingVersions = false
    @Published var versionError: String?
    @Published var installError: String?
    @Published var status: String?
    @Published var waiting = false
    @Published var busy = false

    private var targetVersion: DowngradeVersionItem?
    private var waitStart: Date?
    private var pollToken = UUID()
    private var lookupStarted = false
    private var versionsStarted = false

    init(app: DowngradeAppItem) {
        self.adamID = app.adamID
        self.bundleID = app.bundleID
        self.name = app.name
        self.currentVersion = app.version
        self.currentExternalID = app.externalVersionID
    }

    func startIfNeeded() {
        refreshInstalled()
        if adamID > 0 {
            if bundleID.isEmpty {
                resolveBundleIDAndLoad()
            } else {
                loadVersionsIfNeeded()
            }
        } else if !bundleID.isEmpty {
            resolveAdamIDAndLoad()
        } else {
            loadingVersions = false
            versionError = L("Missing App Store identifier.")
        }
    }

    func resolveAdamIDAndLoad() {
        guard !lookupStarted else { return }
        lookupStarted = true
        loadingVersions = true
        versionError = nil
        let bid = bundleID
        LaraAppDowngrade.lookupAdamID(forBundleID: bid) { [weak self] newAdamID, error in
            DispatchQueue.main.async {
                guard let self else { return }
                if newAdamID > 0 {
                    self.adamID = newAdamID
                    self.loadVersionsIfNeeded()
                } else {
                    self.loadingVersions = false
                    self.versionError = error?.localizedDescription ?? L("Could not find this app on the App Store.")
                }
            }
        }
    }

    func resolveBundleIDAndLoad() {
        guard !lookupStarted else { return }
        lookupStarted = true
        loadingVersions = true
        versionError = nil
        let aid = adamID
        LaraAppDowngrade.lookupAppInfo(forAdamID: aid) { [weak self] bundleID, name, error in
            DispatchQueue.main.async {
                guard let self else { return }
                if let bundleID, !bundleID.isEmpty {
                    self.bundleID = bundleID
                    if let name, !name.isEmpty {
                        self.name = name
                    }
                    self.loadVersionsIfNeeded()
                } else {
                    self.loadingVersions = false
                    self.versionError = error?.localizedDescription ?? L("Could not find this app on the App Store.")
                }
            }
        }
    }

    func loadVersionsIfNeeded(force: Bool = false) {
        guard adamID > 0 else { return }
        if versionsStarted && !force { return }
        versionsStarted = true
        loadingVersions = true
        versionError = nil
        let aid = adamID
        LaraAppDowngrade.fetchVersions(forAdamID: aid) { [weak self] list, error in
            DispatchQueue.main.async {
                guard let self else { return }
                self.loadingVersions = false
                if let list, !list.isEmpty {
                    self.versions = list.map { DowngradeVersionItem(version: $0) }
                } else {
                    self.versions = []
                    self.versionError = error?.localizedDescription ?? L("No version history found. Enter a version ID manually.")
                }
            }
        }
    }

    func refreshInstalled() {
        guard !bundleID.isEmpty else { return }
        let bid = bundleID
        LaraAppDowngrade.installedVersion(forBundleID: bid) { [weak self] version, externalID, installed in
            DispatchQueue.main.async {
                guard let self else { return }
                if let version, !version.isEmpty {
                    self.currentVersion = version
                }
                if externalID > 0 {
                    self.currentExternalID = externalID
                }
                self.checkCompletion(installed: installed, version: version ?? "", externalID: externalID)
            }
        }
    }

    func startDowngrade(_ version: DowngradeVersionItem) {
        guard !busy, !waiting else { return }
        installError = nil
        status = L("Checking installed app...")
        busy = true
        targetVersion = version
        let aid = adamID
        let eid = version.externalVersionID
        let bid = bundleID
        let name = self.name
        Task { @MainActor in
            let check = await LaraDowngradeOffload.prepareForInstall(bundleID: bid, appName: name)
            if case .failure(let offloadError) = check {
                self.finishFailure(offloadError.localizedDescription)
                return
            }
            self.status = L("Starting...")
            LaraAppDowngrade.prepare(forAdamID: aid, versionID: eid, bundleID: bid, progress: { [weak self] message in
                DispatchQueue.main.async {
                    self?.status = message
                }
            }, completion: { [weak self] prepared, error in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if let error {
                        self.finishFailure(error.localizedDescription)
                        return
                    }
                    guard let prepared else {
                        self.finishFailure(L("Could not prepare the downgrade."))
                        return
                    }
                    self.status = LF("Preparing %@ for installation...", prepared.appName)
                    Task { @MainActor in
                        let result = await LaraDowngradeOffload.prepareForInstall(bundleID: prepared.bundleID, appName: prepared.appName)
                        if case .failure(let offloadError) = result {
                            self.finishFailure(offloadError.localizedDescription)
                            return
                        }
                        self.status = L("Opening installer...")
                        LaraAppDowngrade.installPreparedDowngrade(prepared, progress: { [weak self] message in
                            DispatchQueue.main.async {
                                self?.status = message
                            }
                        }, completion: { [weak self] error in
                            DispatchQueue.main.async {
                                guard let self else { return }
                                self.busy = false
                                if let error {
                                    self.installError = error.localizedDescription
                                    self.status = nil
                                } else {
                                    self.waiting = true
                                    self.waitStart = Date()
                                    self.status = LF("Install prompted for version %@. Confirm the system prompt and keep lara open.", version.displayVersion)
                                    self.beginPolling()
                                }
                            }
                        })
                    }
                }
            })
        }
    }

    private func finishFailure(_ message: String) {
        busy = false
        installError = message
        status = nil
    }

    private func beginPolling() {
        pollToken = UUID()
        poll()
    }

    func stopPolling() {
        waiting = false
        pollToken = UUID()
    }

    private func poll() {
        guard waiting else { return }
        let token = pollToken
        refreshInstalled()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self, self.waiting, self.pollToken == token else { return }
            if let start = self.waitStart, Date().timeIntervalSince(start) > 300 {
                self.waiting = false
                self.status = L("Request sent. If the app did not change, check the App Store or your purchase history.")
                return
            }
            self.poll()
        }
    }

    private func checkCompletion(installed: Bool, version: String, externalID: Int64) {
        guard waiting, let target = targetVersion else { return }
        if externalID > 0 && externalID == target.externalVersionID {
            waiting = false
            currentVersion = version
            currentExternalID = externalID
            status = LF("Installed version %@.", target.displayVersion)
            return
        }
        if !target.displayVersion.isEmpty && version == target.displayVersion {
            waiting = false
            currentVersion = version
            currentExternalID = externalID
            status = LF("Installed version %@.", target.displayVersion)
            return
        }
        if installed && externalID > 0 && externalID != target.externalVersionID {
            currentVersion = version
            currentExternalID = externalID
        }
    }
}

struct AppDowngradeDetailView: View {
    let app: DowngradeAppItem
    @ObservedObject private var mgr = laramgr.shared
    @StateObject private var model: AppDowngradeDetailModel
    @State private var query = ""
    @State private var selectedVersion: DowngradeVersionItem?
    @State private var manualVersionID = ""

    init(app: DowngradeAppItem) {
        self.app = app
        _model = StateObject(wrappedValue: AppDowngradeDetailModel(app: app))
    }

    private var filteredVersions: [DowngradeVersionItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return model.versions }
        let q = trimmed.lowercased()
        return model.versions.filter {
            $0.displayVersion.lowercased().contains(q) ||
            String($0.externalVersionID).contains(q) ||
            $0.date.lowercased().contains(q)
        }
    }

    var body: some View {
        List {
            Section {
                HStack(spacing: 12) {
                    if let icon = app.icon {
                        Image(uiImage: icon)
                            .resizable()
                            .frame(width: 52, height: 52)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    } else {
                        Image(systemName: "app.dashed")
                            .frame(width: 52, height: 52)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(model.name)
                            .font(.headline)
                        Text(model.bundleID)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                        HStack(spacing: 8) {
                            Text(LF("Installed: %@", model.currentVersion.isEmpty ? "?" : model.currentVersion))
                                .font(.caption2)
                                .foregroundColor(.secondary)
                            if model.adamID > 0 {
                                Text("ID \(model.adamID)")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                }
            }

            if model.busy || model.waiting {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(model.status ?? L("Working..."))
                            .font(.subheadline)
                    }
                }
            } else if let status = model.status {
                Section {
                    PlainAlert(title: "Status", icon: "checkmark.circle", text: status, color: .green)
                }
            }

            if let installError = model.installError {
                Section {
                    PlainAlert(title: "Install Failed", icon: "exclamationmark.triangle", text: installError, color: .red)
                }
            }

            Section {
                HStack {
                    TextField("Search versions", text: $query)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button(action: { model.loadVersionsIfNeeded(force: true) }) {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(model.loadingVersions || model.busy || model.waiting)
                }
                HStack {
                    TextField("Version ID", text: $manualVersionID)
                        .keyboardType(.numberPad)
                    Button("Use ID") {
                        if let id = Int64(manualVersionID.trimmingCharacters(in: .whitespacesAndNewlines)), id > 0 {
                            selectedVersion = DowngradeVersionItem(displayVersion: "ID \(id)", externalVersionID: id)
                        }
                    }
                    .disabled(model.busy || model.waiting || manualVersionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if model.loadingVersions {
                    HStack {
                        Text("Loading versions...")
                        Spacer()
                        ProgressView()
                    }
                } else if let error = model.versionError {
                    PlainAlert(title: "Version List", icon: "exclamationmark.triangle", text: error, color: .orange)
                } else if filteredVersions.isEmpty {
                    Text(query.isEmpty ? "No versions found." : "No matches.")
                        .foregroundColor(.secondary)
                } else {
                    ForEach(filteredVersions) { version in
                        Button {
                            selectedVersion = version
                        } label: {
                            AppDowngradeVersionRow(version: version, isCurrent: version.externalVersionID == model.currentExternalID || (!version.displayVersion.isEmpty && version.displayVersion == model.currentVersion))
                        }
                        .buttonStyle(.plain)
                        .disabled(model.busy || model.waiting)
                    }
                }
            } header: {
                HeaderLabel(text: "Versions", icon: "clock.arrow.circlepath")
            } footer: {
                Text("Delete the installed app first (including any offloaded copy); OTA installation cannot overwrite an installed app. Then choose a version to download and install. Keep lara open during the download and installation.")
            }
        }
        .navigationTitle("Downgrade")
        .onAppear {
            if mgr.sbxready {
                model.startIfNeeded()
            }
        }
        .onDisappear {
            model.stopPolling()
        }
        .alert(item: $selectedVersion) { version in
            Alert(
                title: Text(LF("Downgrade to %@?", version.displayVersion)),
                message: Text(LF("Version ID: %lld", version.externalVersionID)),
                primaryButton: .default(Text("Downgrade")) {
                    model.startDowngrade(version)
                },
                secondaryButton: .cancel()
            )
        }
    }
}

struct AppDowngradeVersionRow: View {
    let version: DowngradeVersionItem
    let isCurrent: Bool

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(version.displayVersion)
                        .font(.headline)
                    if isCurrent {
                        Text("Current")
                            .font(.caption2)
                            .fontWeight(.semibold)
                            .foregroundColor(.green)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.green.opacity(0.12))
                            .clipShape(Capsule())
                    }
                }
                HStack(spacing: 8) {
                    Text("ID \(version.externalVersionID)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    if !version.date.isEmpty {
                        Text(version.date)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                }
                if version.size > 0 {
                    Text(downgradeFormatSize(version.size))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
            Spacer()
            Image(systemName: "arrow.down.circle")
                .foregroundColor(.accentColor)
        }
        .contentShape(Rectangle())
    }
}
