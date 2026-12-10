import SwiftUI
import FerryCore
import UniformTypeIdentifiers

struct ServerEditorSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let server: Server?

    @State private var name = ""
    @State private var host = ""
    @State private var user = ""
    @State private var port = ""
    @State private var keyFile = ""
    @State private var startPath = ""
    @State private var group = ""
    @State private var password = ""
    @State private var hasSavedPassword = false
    @State private var testing = false
    @State private var testResult: (ok: Bool, message: String)?

    // Amazon S3
    enum Kind: String, CaseIterable { case sftp = "SFTP / SSH", s3 = "Amazon S3" }
    enum S3Auth: String, CaseIterable { case keys = "Access key", profile = "AWS CLI profile" }
    @State private var kind: Kind = .sftp
    @State private var s3Auth: S3Auth = .keys
    @State private var accessKeyID = ""
    @State private var secretKey = ""
    @State private var hasSavedSecret = false
    @State private var profile = "default"
    @State private var region = ""
    @State private var bucket = ""
    @State private var endpoint = ""
    @State private var profiles: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(server == nil ? "Add Server" : "Edit Server")
                .font(.title2.weight(.semibold))
                .padding([.horizontal, .top], 20)

            if server == nil {
                Picker("", selection: $kind) {
                    ForEach(Kind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 260)
                .padding([.horizontal, .top], 20)
                .onChange(of: kind) { _, _ in testResult = nil }
            }

            if kind == .s3 { s3Form } else { sftpForm }

            if let v = validationMessage {
                Label(v, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.callout)
                    .padding(.horizontal, 20)
            }
            HStack {
                Button(testing ? "Testing…" : "Test Connection") { test() }
                    .disabled(testing || !canSave)
                if let r = testResult {
                    Image(systemName: r.ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                        .foregroundStyle(r.ok ? .green : .red)
                    Text(r.message).font(.caption).lineLimit(3).textSelection(.enabled)
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(server == nil ? "Add" : "Save") { save(connect: false) }
                    .disabled(!canSave)
                Button(server == nil ? "Add & Connect" : "Save & Connect") { save(connect: true) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
            .padding(20)
        }
        .frame(width: 560)
        .onAppear(perform: load)
    }

    private var s3Form: some View {
        Form {
            Section {
                TextField("Name", text: $name, prompt: Text("Client site – S3"))
                Picker("Sign in with", selection: $s3Auth) {
                    ForEach(S3Auth.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                if s3Auth == .keys {
                    TextField("Access key ID", text: $accessKeyID, prompt: Text("AKIA…"))
                        .font(.system(.body, design: .monospaced))
                    SecureField("Secret access key", text: $secretKey,
                                prompt: Text(hasSavedSecret ? "Saved in Keychain (type to replace)" : "Paste the secret key"))
                } else {
                    Picker("Profile", selection: $profile) {
                        ForEach(profiles.isEmpty ? ["default"] : profiles, id: \.self) { Text($0).tag($0) }
                    }
                    .onChange(of: profile) { _, p in
                        if region.isEmpty, let r = AWSProfiles.region(for: p) { region = r }
                    }
                }
            } footer: {
                Text(s3Auth == .keys
                     ? "The secret key is stored in your macOS Keychain. Create keys in AWS IAM; read-only keys work for browsing and downloading."
                     : "Uses ~/.aws/credentials and ~/.aws/config, like the aws command. SSO and role profiles need AWS CLI v2.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                TextField("Bucket", text: $bucket, prompt: Text("Optional. Leave empty to see every bucket"))
                TextField("Region", text: $region, prompt: Text("us-east-1"))
                TextField("Endpoint", text: $endpoint, prompt: Text("Only for S3-compatible services (R2, Spaces, Wasabi…)"))
            } footer: {
                Text("Give a bucket if the keys are only allowed into that bucket. Ferry finds each bucket's region by itself on AWS.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                TextField("Start folder", text: $startPath, prompt: Text("Optional, e.g. /my-bucket/assets"))
                TextField("Group / note", text: $group, prompt: Text("Optional, e.g. Client name"))
            }
        }
        .formStyle(.grouped)
    }

    private var sftpForm: some View {
            Form {
                Section {
                    TextField("Name", text: $name, prompt: Text("Client site – production"))
                    TextField("Host", text: $host, prompt: Text("example.com, 1.2.3.4, or an ~/.ssh/config alias"))
                    TextField("Username", text: $user, prompt: Text("Optional, uses ssh config / your Mac username"))
                    TextField("Port", text: $port, prompt: Text("22"))
                }
                Section {
                    SecureField("Password", text: $password,
                                prompt: Text(hasSavedPassword ? "Saved in Keychain (type to replace)" : "Leave empty to use SSH keys"))
                    HStack {
                        TextField("SSH key", text: $keyFile, prompt: Text("Optional, e.g. ~/.ssh/id_ed25519"))
                        Button("Choose…") { chooseKey() }
                    }
                    if hasSavedPassword {
                        Button("Forget Saved Password", role: .destructive) {
                            if let server { Keychain.deletePassword(for: server.id) }
                            hasSavedPassword = false
                        }
                    }
                } footer: {
                    Text("Passwords are stored in your macOS Keychain. Key-based logins use your normal ssh setup, including ssh-agent.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section {
                    TextField("Start folder", text: $startPath, prompt: Text("Optional, e.g. /var/www/html"))
                    TextField("Group / note", text: $group, prompt: Text("Optional, e.g. Client name"))
                }
            }
            .formStyle(.grouped)
    }

    private var canSave: Bool { kind == .s3 ? makeS3() != nil : makeTarget() != nil }

    private func makeS3() -> S3Settings? {
        let b = bucket.trimmingCharacters(in: .whitespaces).lowercased()
        let r = region.trimmingCharacters(in: .whitespaces).lowercased()
        let e = endpoint.trimmingCharacters(in: .whitespaces)
        if !b.isEmpty && !S3Settings.isValidBucket(b) { return nil }
        if !r.isEmpty && !S3Settings.isValidRegion(r) { return nil }
        if !e.isEmpty, URL(string: e.hasPrefix("http") ? e : "https://" + e)?.host == nil { return nil }
        var st = S3Settings(region: r.isEmpty ? (s3Auth == .profile ? AWSProfiles.region(for: profile) ?? "us-east-1" : "us-east-1") : r,
                            bucket: b.isEmpty ? nil : b, endpoint: e.isEmpty ? nil : e)
        switch s3Auth {
        case .keys:
            let id = accessKeyID.trimmingCharacters(in: .whitespaces)
            guard !id.isEmpty, !id.contains(" ") else { return nil }
            guard !secretKey.isEmpty || hasSavedSecret else { return nil }
            st.accessKeyID = id
        case .profile:
            st.profile = profile
        }
        return st
    }

    private func load() {
        profiles = AWSProfiles.names()
        if profiles.contains("default") { profile = "default" } else if let f = profiles.first { profile = f }
        guard let s = server else { return }
        name = s.name
        startPath = s.initialPath ?? ""
        group = s.group ?? ""
        if let st = s.s3 {
            kind = .s3
            s3Auth = st.usesProfile ? .profile : .keys
            accessKeyID = st.accessKeyID ?? ""
            hasSavedSecret = !st.usesProfile && Keychain.password(for: s.id) != nil
            if st.usesProfile { profile = st.profileName }
            region = st.region
            bucket = st.bucket ?? ""
            endpoint = st.endpoint ?? ""
            return
        }
        host = s.target.host
        user = s.target.user ?? ""
        port = s.target.port.map(String.init) ?? ""
        keyFile = s.target.identityFile ?? ""
        startPath = s.initialPath ?? ""
        group = s.group ?? ""
        hasSavedPassword = Keychain.password(for: s.id) != nil
    }

    private func makeTarget() -> SSHTarget? {
        let h = host.trimmingCharacters(in: .whitespaces)
        guard !h.isEmpty, !h.hasPrefix("-"), !h.contains(" ") else { return nil }
        // Accept "user@host:port" pasted into the host field.
        var t = SSHTarget.parse(h) ?? SSHTarget(host: h)
        let u = user.trimmingCharacters(in: .whitespaces)
        if !u.isEmpty { t.user = u }
        if let p = Int(port.trimmingCharacters(in: .whitespaces)) { t.port = p }
        let k = keyFile.trimmingCharacters(in: .whitespaces)
        t.identityFile = k.isEmpty ? nil : k
        return t.isValid ? t : nil
    }

    private var validationMessage: String? {
        if kind == .s3 {
            let b = bucket.trimmingCharacters(in: .whitespaces).lowercased()
            if !b.isEmpty && !S3Settings.isValidBucket(b) { return "Bucket names are 3–63 lowercase letters, numbers, dots and hyphens." }
            let r = region.trimmingCharacters(in: .whitespaces).lowercased()
            if !r.isEmpty && !S3Settings.isValidRegion(r) { return "Regions look like us-east-1 or eu-west-2." }
            if s3Auth == .profile && profiles.isEmpty { return "No AWS profiles found in ~/.aws. Use an access key instead, or run aws configure." }
            return nil
        }
        guard !host.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        var t = SSHTarget(host: host.trimmingCharacters(in: .whitespaces))
        let u = user.trimmingCharacters(in: .whitespaces)
        if !u.isEmpty { t.user = u }
        if !port.isEmpty { t.port = Int(port) ?? -1 }
        if !keyFile.isEmpty { t.identityFile = keyFile }
        if let parsed = SSHTarget.parse(host), host.contains("@") || host.contains(":") { t.host = parsed.host }
        return t.validationError
    }

    private func build() -> Server? {
        if kind == .s3 {
            guard let st = makeS3() else { return nil }
            let n = name.trimmingCharacters(in: .whitespaces)
            let sp = startPath.trimmingCharacters(in: .whitespaces)
            let g = group.trimmingCharacters(in: .whitespaces)
            var s = server ?? .s3(name: "", settings: st)
            s.name = n.isEmpty ? st.displayString : n
            s.s3 = st
            s.initialPath = sp.isEmpty ? nil : sp
            s.group = g.isEmpty ? nil : g
            s.source = .custom
            return s
        }
        guard let t = makeTarget() else { return nil }
        let n = name.trimmingCharacters(in: .whitespaces)
        let sp = startPath.trimmingCharacters(in: .whitespaces)
        let g = group.trimmingCharacters(in: .whitespaces)
        var s = server ?? .custom(name: "", target: t)
        s.name = n.isEmpty ? t.displayString : n
        s.target = t
        s.initialPath = sp.isEmpty ? nil : sp
        s.group = g.isEmpty ? nil : g
        s.source = .custom
        return s
    }

    private func save(connect: Bool) {
        guard let s = build() else { return }
        if server == nil { model.servers.add(s) } else { model.servers.update(s) }
        if kind == .s3 {
            if s3Auth == .keys && !secretKey.isEmpty { Keychain.setPassword(secretKey, for: s.id) }
            if s3Auth == .profile { Keychain.deletePassword(for: s.id) }
        } else if !password.isEmpty { Keychain.setPassword(password, for: s.id) }
        dismiss()
        if connect {
            model.pool.disconnect(s)
            model.open(s)
        }
    }

    private func test() {
        guard let s = build() else { return }
        testing = true
        testResult = nil
        if let st = s.s3 {
            // Try the typed secret without saving it.
            let typed = secretKey, savedID = server?.id
            Task {
                defer { testing = false }
                let fs = S3FileSystem(settings: st, credentials: {
                    if st.usesProfile { return try await AWSProfiles.credentials(for: st.profileName) }
                    let secret = typed.isEmpty ? (savedID.flatMap { Keychain.password(for: $0) } ?? "") : typed
                    return S3Credentials(accessKeyID: st.accessKeyID ?? "", secretAccessKey: secret)
                })
                do {
                    try await fs.start()
                    let top = try await fs.listDirectory(try await fs.realpath("."))
                    let what = st.bucket == nil ? "\(top.count) bucket\(top.count == 1 ? "" : "s") visible" : "\(top.count) item\(top.count == 1 ? "" : "s") at the top of \(st.bucket!)"
                    testResult = (true, "Connected. \(what).")
                } catch {
                    testResult = (false, error.localizedDescription)
                }
                fs.close()
            }
            return
        }
        // Use a throwaway id so a typed password is tried without saving it yet.
        var probe = s
        probe.id = "probe-\(UUID().uuidString)"
        if !password.isEmpty { Keychain.setPassword(password, for: probe.id) }
        else if let existing = server.flatMap({ Keychain.password(for: $0.id) }) { Keychain.setPassword(existing, for: probe.id) }
        Task {
            defer {
                Keychain.deletePassword(for: probe.id)
                testing = false
            }
            let conn = SFTPConnection(executable: SSHCommand.sshPath,
                                      arguments: SSHCommand.sftpArguments(for: probe.target, multiplex: false),
                                      environment: ConnectionPool.environment(for: probe))
            do {
                try await conn.start(timeout: 30)
                let home = try await conn.realpath(".")
                testResult = (true, "Connected. Home folder: \(home)")
            } catch {
                testResult = (false, error.localizedDescription)
            }
            conn.close()
        }
    }

    private func chooseKey() {
        let panel = NSOpenPanel()
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        panel.showsHiddenFiles = true
        panel.message = "Choose a private key"
        if panel.runModal() == .OK, let url = panel.url {
            keyFile = url.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")
        }
    }
}

struct BulkAddSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var group = ""

    private var parsed: (servers: [Server], errors: [String]) {
        ServerStore.parseBulk(text, group: group.isEmpty ? nil : group)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Several Servers").font(.title2.weight(.semibold))
            Text("One server per line: **name, user@host:port, /start/folder**. Only the host is required.")
                .font(.callout).foregroundStyle(.secondary)
            ZStack(alignment: .topLeading) {
                TextEditor(text: $text)
                    .font(.system(.body, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .padding(6)
                if text.isEmpty {
                    Text("""
                    Acme production, deploy@acme.com, /var/www/acme
                    Acme staging, deploy@staging.acme.com:2222
                    bob@203.0.113.10
                    """)
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 11).padding(.vertical, 6)
                    .allowsHitTesting(false)
                }
            }
            .frame(height: 220)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: .separatorColor)))

            TextField("Group / note for all of these (optional)", text: $group)

            let p = parsed
            HStack {
                if !p.servers.isEmpty {
                    Label("\(p.servers.count) server\(p.servers.count == 1 ? "" : "s") ready", systemImage: "checkmark.circle")
                        .foregroundStyle(.green)
                }
                if !p.errors.isEmpty {
                    Label("\(p.errors.count) line\(p.errors.count == 1 ? "" : "s") not understood", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                        .help(p.errors.joined(separator: "\n"))
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add \(p.servers.count)") {
                    for s in p.servers { model.servers.add(s) }
                    model.toast("Added \(p.servers.count) servers", systemImage: "server.rack")
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(p.servers.isEmpty)
            }
            .font(.callout)

            Text("Passwords can be added afterwards with Edit, or Ferry will ask the first time you connect and offer to save them in Keychain. Hosts already in ~/.ssh/config show up automatically, so you don't need to add those.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(20)
        .frame(width: 600)
    }
}
