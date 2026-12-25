import SwiftUI
import AppKit
import CryptoKit
import UniformTypeIdentifiers

// MARK: - Model

struct AppInfo {
    let url: URL
    let name: String
    let bundleID: String
    let teamID: String
    let executableSHA256: String
    let icon: NSImage
}

enum RenameError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let m) = self { return m }; return nil }
}

func executableURL(for app: URL) -> URL? {
    guard let bundle = Bundle(url: app),
          let executable = bundle.infoDictionary?["CFBundleExecutable"] as? String else { return nil }
    return app.appendingPathComponent("Contents/MacOS").appendingPathComponent(executable)
}

func sha256(of url: URL) throws -> String {
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    var hasher = SHA256()
    while true {
        let chunk = try file.read(upToCount: 1024 * 1024) ?? Data()
        if chunk.isEmpty { break }
        hasher.update(data: chunk)
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

func executableSHA256(for app: URL) -> String {
    guard let executable = executableURL(for: app) else { return "" }
    return (try? sha256(of: executable)) ?? ""
}

func teamID(for app: URL) -> String {
    guard let output = try? run("/usr/bin/codesign", ["-dvvv", app.path]) else { return "" }
    for line in output.split(separator: "\n") {
        guard line.hasPrefix("TeamIdentifier=") else { continue }
        let value = line.dropFirst("TeamIdentifier=".count)
        return value == "not set" ? "" : String(value)
    }
    return ""
}

func loadAppInfo(_ url: URL) -> AppInfo? {
    guard url.pathExtension == "app", let bundle = Bundle(url: url) else { return nil }
    let info = bundle.infoDictionary ?? [:]
    let name = (info["CFBundleDisplayName"] as? String)
        ?? (info["CFBundleName"] as? String)
        ?? url.deletingPathExtension().lastPathComponent
    return AppInfo(url: url, name: name,
                   bundleID: bundle.bundleIdentifier ?? "",
                   teamID: teamID(for: url),
                   executableSHA256: executableSHA256(for: url),
                   icon: NSWorkspace.shared.icon(forFile: url.path))
}

@discardableResult
func run(_ tool: String, _ args: [String]) throws -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: tool)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    try p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    let out = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    if p.terminationStatus != 0 {
        let name = (tool as NSString).lastPathComponent, code = Int(p.terminationStatus)
        throw RenameError.message(String(localized: "\(name) exited with code \(code): \(out)"))
    }
    return out
}

/// Reads a plist (or .strings) file, lets `edit` mutate it, writes it back in the original format.
func editPlist(_ url: URL, _ edit: (inout [String: Any]) -> Bool) throws {
    let data = try Data(contentsOf: url)
    var format = PropertyListSerialization.PropertyListFormat.xml
    guard var dict = try PropertyListSerialization.propertyList(from: data, options: [], format: &format) as? [String: Any] else {
        throw RenameError.message(String(localized: "Can't read \(url.lastPathComponent)"))
    }
    guard edit(&dict) else { return }
    // OpenStep (.strings) can't be written back — save as XML, bundles accept it.
    let outFormat: PropertyListSerialization.PropertyListFormat = format == .openStep ? .xml : format
    let out = try PropertyListSerialization.data(fromPropertyList: dict, format: outFormat, options: 0)
    try out.write(to: url, options: .atomic)
}

/// Builds an .icns from any image (or copies it as is if it's already .icns).
func writeICNS(from source: URL, to dest: URL) throws {
    let fm = FileManager.default
    if source.pathExtension.lowercased() == "icns" {
        if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
        try fm.copyItem(at: source, to: dest)
        return
    }
    guard let image = NSImage(contentsOf: source) else {
        throw RenameError.message(String(localized: "Can't open image \(source.lastPathComponent)"))
    }
    let iconset = fm.temporaryDirectory
        .appendingPathComponent(UUID().uuidString).appendingPathExtension("iconset")
    try fm.createDirectory(at: iconset, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: iconset) }

    let variants: [(Int, String)] = [
        (16, "16x16"), (32, "16x16@2x"), (32, "32x32"), (64, "32x32@2x"),
        (128, "128x128"), (256, "128x128@2x"), (256, "256x256"), (512, "256x256@2x"),
        (512, "512x512"), (1024, "512x512@2x"),
    ]
    for (px, name) in variants {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                         isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { continue }
        NSGraphicsContext.saveGraphicsState()
        let ctx = NSGraphicsContext(bitmapImageRep: rep)
        ctx?.imageInterpolation = .high
        NSGraphicsContext.current = ctx
        // Aspect-fit into the square.
        let size = image.size
        let scale = min(CGFloat(px) / max(size.width, 1), CGFloat(px) / max(size.height, 1))
        let w = size.width * scale, h = size.height * scale
        image.draw(in: NSRect(x: (CGFloat(px) - w) / 2, y: (CGFloat(px) - h) / 2, width: w, height: h))
        NSGraphicsContext.restoreGraphicsState()
        try rep.representation(using: .png, properties: [:])?
            .write(to: iconset.appendingPathComponent("icon_\(name).png"))
    }
    if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
    try run("/usr/bin/iconutil", ["-c", "icns", iconset.path, "-o", dest.path])
}

struct SigningIdentity: Identifiable, Equatable {
    let id: String
    let name: String
    let teamID: String
}

func loadSigningIdentities() -> [SigningIdentity] {
    guard let output = try? run("/usr/bin/security", ["find-identity", "-v", "-p", "codesigning"]),
          let regex = try? NSRegularExpression(pattern: #"^\s*\d+\)\s+([0-9A-F]{40})\s+\"([^\"]+)\"$"#) else { return [] }
    var identities: [SigningIdentity] = []
    for line in output.split(separator: "\n") {
        let line = String(line), nsLine = line as NSString
        let range = NSRange(location: 0, length: nsLine.length)
        guard let match = regex.firstMatch(in: line, range: range) else { continue }
        let id = nsLine.substring(with: match.range(at: 1))
        let name = nsLine.substring(with: match.range(at: 2))
        guard let teamRange = name.range(of: #"\(([A-Za-z0-9]{10})\)"#, options: .regularExpression) else { continue }
        let teamID = String(name[teamRange].dropFirst().dropLast()).uppercased()
        identities.append(SigningIdentity(id: id, name: name, teamID: teamID))
    }
    return identities
}

struct Options {
    var newName: String
    var newBundleID: String
    var newTeamID: String
    var signingIdentity: SigningIdentity?
    var newIcon: URL?
    var makeCopy: Bool
    var resign: Bool
    var removeQuarantine: Bool
}

func process(_ app: AppInfo, _ o: Options, log: @escaping (String) -> Void) throws -> URL {
    guard o.resign || o.newTeamID == app.teamID else {
        throw RenameError.message(String(localized: "Changing Team ID requires re-signing"))
    }
    if o.resign && !o.newTeamID.isEmpty {
        guard let identity = o.signingIdentity, identity.teamID == o.newTeamID else {
            throw RenameError.message(String(localized: "No installed codesigning identity for Team ID \(o.newTeamID)"))
        }
    }
    if !app.executableSHA256.isEmpty {
        log(String(localized: "Executable SHA-256 (before): \(app.executableSHA256)"))
    }
    let fm = FileManager.default
    let parent = app.url.deletingLastPathComponent()
    let target = parent.appendingPathComponent(o.newName).appendingPathExtension("app")
    let nameChanged = target.standardizedFileURL != app.url.standardizedFileURL

    var work = app.url
    if o.makeCopy {
        guard !fm.fileExists(atPath: target.path) else {
            throw RenameError.message(String(localized: "\(target.lastPathComponent) already exists in \(parent.path)"))
        }
        log(String(localized: "Copying to \(target.path)…"))
        try run("/usr/bin/ditto", [app.url.path, target.path])
        work = target
    } else if nameChanged && fm.fileExists(atPath: target.path) {
        throw RenameError.message(String(localized: "\(target.lastPathComponent) already exists"))
    }

    let contents = work.appendingPathComponent("Contents")
    let resources = contents.appendingPathComponent("Resources")
    let iconFileName = "AppRenamerIcon"
    if let icon = o.newIcon {
        log(String(localized: "Building icon from \(icon.lastPathComponent)…"))
        try fm.createDirectory(at: resources, withIntermediateDirectories: true)
        try writeICNS(from: icon, to: resources.appendingPathComponent(iconFileName).appendingPathExtension("icns"))
    }

    log(String(localized: "Updating Info.plist…"))
    try editPlist(contents.appendingPathComponent("Info.plist")) { d in
        d["CFBundleIdentifier"] = o.newBundleID
        d["CFBundleName"] = o.newName
        d["CFBundleDisplayName"] = o.newName
        if o.newIcon != nil {
            d["CFBundleIconFile"] = iconFileName
            // An icon from Assets.car (CFBundleIconName) wins over CFBundleIconFile.
            d.removeValue(forKey: "CFBundleIconName")
        }
        return true
    }

    // Localized names override Info.plist in Finder/Dock.
    if let items = try? fm.contentsOfDirectory(at: resources, includingPropertiesForKeys: nil) {
        for lproj in items where lproj.pathExtension == "lproj" {
            let strings = lproj.appendingPathComponent("InfoPlist.strings")
            guard fm.fileExists(atPath: strings.path) else { continue }
            try? editPlist(strings) { d in
                var changed = false
                for key in ["CFBundleName", "CFBundleDisplayName"] where d[key] != nil {
                    d[key] = o.newName; changed = true
                }
                if changed { log(String(localized: "Updated \(lproj.lastPathComponent)/InfoPlist.strings")) }
                return changed
            }
        }
    }

    if !o.makeCopy && nameChanged {
        log(String(localized: "Renaming to \(target.lastPathComponent)…"))
        try fm.moveItem(at: work, to: target)
        work = target
    }

    if o.removeQuarantine {
        log(String(localized: "Removing quarantine…"))
        _ = try? run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", work.path])
    }
    if o.resign {
        var args = ["--force", "--deep"]
        if let identity = o.signingIdentity, !o.newTeamID.isEmpty {
            log(String(localized: "Re-signing with \(identity.name)…"))
            args += ["--sign", identity.id, "--team-identifier", o.newTeamID]
        } else {
            log(String(localized: "Re-signing ad-hoc…"))
            args += ["--sign", "-"]
        }
        try run("/usr/bin/codesign", args + [work.path])
    }
    let finalHash = executableSHA256(for: work)
    if !finalHash.isEmpty {
        log(String(localized: "Executable SHA-256 (after): \(finalHash)"))
    }

    let lsregister = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
    _ = try? run(lsregister, ["-f", work.path])
    _ = try? run("/usr/bin/touch", [work.path])
    return work
}

// MARK: - Random identity

/// Coined, plausible-looking identities in the style of real indie apps — not UUID gibberish.
enum Identity {
    private static let lead = ["Al", "Astra", "Bram", "Cor", "Cy", "Dawn", "Delft", "Dura", "Dyna",
                               "Echo", "Ember", "Fern", "Flux", "Glim", "Halo", "Lith", "Lumo", "Lyn",
                               "Mesa", "Mira", "Nimb", "Nova", "Orb", "Ora", "Pix", "Quil", "Rial",
                               "Rune", "Sable", "Sola", "Tess", "Tide", "Umbra", "Vale", "Vel", "Vio",
                               "Wind", "Wren", "Zest", "Zephy"]
    /// Word halves mixed into a made-up brand word ("Mira" + "fy" → "Mirafy").
    private static let tail = ["bit", "by", "do", "dust", "elo", "fy", "ify", "ix", "kin", "line", "lo",
                               "loom", "matic", "mo", "na", "nest", "ora", "ra", "ry", "soft", "spark",
                               "stone", "spring", "tide", "ura", "va", "vector", "wave", "wise"]
    /// Real-ish second words for compound names ("… Flow", "… Studio").
    private static let words = ["Board", "Books", "Deck", "Desk", "Flow", "Hub", "Ink", "Kit", "List",
                                "Maker", "Mate", "Notes", "Pal", "Player", "Studio", "Sync", "Vault"]
    private static let tlds = ["com", "io", "net", "co", "app", "dev"]

    private static func pick<T>(_ a: [T]) -> T { a.randomElement()! }
    /// Coined brand word: "Mira" + "fy" → "Mirafy".
    private static func word() -> String { pick(lead) + pick(tail) }

    /// A plausible app name: a coined word, sometimes with a compound second word ("Tide Maker").
    static func appName() -> String {
        let w = word()
        return Int.random(in: 0..<100) < 30 ? "\(w) \(pick(words))" : w
    }

    /// The bundle ID matching a name — `com.company.appslug`, sometimes the shorter `company.appslug`.
    /// Pass the app name to build the slug ("Mira Flow" → "miraflow"); otherwise invents one.
    static func bundleID(for name: String? = nil) -> String {
        let app = slug(name?.isEmpty == false ? name! : appName())
        let company = slug(word())
        return Int.random(in: 0..<100) < 15 ? "\(company).\(app)" : "\(pick(tlds)).\(company).\(app)"
    }

    /// "Mira Flow" → "miraflow": lowercase, Latin letters and digits only — valid in a bundle ID.
    private static func slug(_ s: String) -> String {
        String(s.lowercased().filter { ($0.isLetter && $0.isASCII) || $0.isNumber })
    }
}

// MARK: - UI

@MainActor
final class ViewModel: ObservableObject {
    @Published var signingIdentities = loadSigningIdentities()
    @Published var app: AppInfo?
    @Published var newName = ""
    @Published var newBundleID = ""
    @Published var newTeamID = ""
    @Published var newIcon: URL?
    @Published var newIconPreview: NSImage?
    @Published var makeCopy = true
    @Published var resign = true
    @Published var removeQuarantine = true
    @Published var log: [String] = []
    @Published var busy = false

    func load(_ url: URL) {
        guard let info = loadAppInfo(url) else {
            log = [String(localized: "Not an .app: \(url.path)")]; return
        }
        app = info
        newName = info.url.deletingPathExtension().lastPathComponent
        newBundleID = info.bundleID
        newTeamID = info.teamID
        newIcon = nil
        newIconPreview = nil
        log = []
    }

    /// Files opened via the Dock icon, Finder's "Open With" or the command line:
    /// the first .app is loaded, the first image becomes the new icon.
    func open(_ urls: [URL]) {
        if let app = urls.first(where: { $0.pathExtension == "app" }) { load(app) }
        if let image = urls.first(where: { $0.pathExtension != "app" }) { setIcon(image) }
    }

    static let imageTypes: [UTType] = [.png, .jpeg, .tiff, .heic, .icns, .image]

    func setIcon(_ url: URL) {
        guard let img = NSImage(contentsOf: url) else {
            log = [String(localized: "Can't open image \(url.lastPathComponent)")]; return
        }
        newIcon = url
        newIconPreview = img
    }

    func chooseIcon() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = Self.imageTypes
        panel.message = String(localized: "A square image, at least 512×512. Best: 1024×1024 PNG with transparency")
        if panel.runModal() == .OK, let url = panel.url { setIcon(url) }
    }

    func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.treatsFilePackagesAsDirectories = false
        if panel.runModal() == .OK, let url = panel.url { load(url) }
    }

    /// Picks a fresh name and a matching bundle ID together.
    func randomize() {
        newName = Identity.appName()
        newBundleID = Identity.bundleID(for: newName)
    }

    var validationError: String? {
        let name = newName.trimmingCharacters(in: .whitespaces)
        if name.isEmpty { return String(localized: "Name is empty") }
        if name.contains("/") || name.contains(":") { return String(localized: "Name must not contain / or :") }
        if newBundleID.range(of: #"^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$"#, options: .regularExpression) == nil {
            return String(localized: "Bundle ID: Latin letters, digits, “-” and dots only (e.g. com.example.app)")
        }
        let teamID = newTeamID.trimmingCharacters(in: .whitespaces)
        if !teamID.isEmpty && teamID.range(of: #"^[A-Za-z0-9]{10}$"#, options: .regularExpression) == nil {
            return String(localized: "Team ID: exactly 10 Latin letters or digits, or leave empty")
        }
        if teamID.uppercased() != (app?.teamID ?? "") && !resign {
            return String(localized: "Changing Team ID requires re-signing")
        }
        if resign && !teamID.isEmpty && !signingIdentities.contains(where: { $0.teamID == teamID.uppercased() }) {
            return String(localized: "No installed codesigning identity for Team ID \(teamID.uppercased())")
        }
        return nil
    }

    func apply() {
        guard let app else { return }
        let teamID = newTeamID.trimmingCharacters(in: .whitespaces).uppercased()
        let identity = signingIdentities.first { $0.teamID == teamID }
        let opts = Options(newName: newName.trimmingCharacters(in: .whitespaces),
                           newBundleID: newBundleID, newTeamID: teamID, signingIdentity: identity,
                           newIcon: newIcon, makeCopy: makeCopy,
                           resign: resign, removeQuarantine: removeQuarantine)
        busy = true
        log = []
        let append: (String) -> Void = { msg in Task { @MainActor in self.log.append(msg) } }
        Task.detached {
            do {
                let result = try process(app, opts, log: append)
                await MainActor.run {
                    let logSoFar = self.log
                    self.busy = false
                    if let info = loadAppInfo(result) { self.load(info.url) }
                    self.log = logSoFar + [String(localized: "✅ Done: \(result.path)")]
                    NSWorkspace.shared.activateFileViewerSelecting([result])
                }
            } catch {
                await MainActor.run {
                    var msg = "❌ \(error.localizedDescription)"
                    if (error as NSError).code == NSFileWriteNoPermissionError || "\(error)".contains("ermission") {
                        msg += "\n" + String(localized: "Try “Make a copy” mode, or allow access in System Settings → Privacy & Security → App Management.")
                    }
                    self.log.append(msg)
                    self.busy = false
                }
            }
        }
    }
}

/// The sparkle button next to a field: generates a value and bounces to confirm it.
struct GenerateButton: View {
    let help: LocalizedStringKey
    let action: () -> Void
    @State private var rolls = 0

    var body: some View {
        Button {
            rolls += 1
            action()
        } label: {
            Image(systemName: "sparkles")
                .symbolRenderingMode(.hierarchical)
                .symbolEffect(.bounce, value: rolls)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .help(help)
    }
}

struct ContentView: View {
    @ObservedObject var vm: ViewModel
    @State var dropTargeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            dropZone
            if vm.app != nil { form }
            if !vm.log.isEmpty {
                ScrollView {
                    Text(vm.log.joined(separator: "\n"))
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 60, maxHeight: 120)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear {
            // `open -a AppRenamer --args /path/App.app [/path/icon.png]`
            let args = CommandLine.arguments.dropFirst().filter { FileManager.default.fileExists(atPath: $0) }
            if !args.isEmpty { vm.open(args.map { URL(fileURLWithPath: $0) }) }
        }
    }

    var dropZone: some View {
        HStack(spacing: 14) {
            if let app = vm.app {
                Image(nsImage: app.icon).resizable().frame(width: 56, height: 56)
                VStack(alignment: .leading, spacing: 3) {
                    Text(app.name).font(.headline)
                    Text(app.bundleID).font(.subheadline).foregroundStyle(.secondary).textSelection(.enabled)
                    Text("Team ID: \(app.teamID.isEmpty ? String(localized: "not set") : app.teamID)")
                        .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    if !app.executableSHA256.isEmpty {
                        Text("SHA-256: \(app.executableSHA256)")
                            .font(.caption.monospaced()).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    }
                    Text(app.url.path).font(.caption).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                }
            } else {
                Image(systemName: "app.dashed").font(.system(size: 40)).foregroundStyle(.secondary)
                Text("Drop an .app here or choose one").foregroundStyle(.secondary)
            }
            Spacer()
            Button("Choose…") { vm.choose() }
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 112)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(dropTargeted ? Color.accentColor : Color.secondary.opacity(0.4),
                              style: StrokeStyle(lineWidth: 1.5, dash: vm.app == nil ? [6] : []))
        )
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            guard let p = providers.first else { return false }
            _ = p.loadObject(ofClass: URL.self) { url, _ in
                if let url { Task { @MainActor in vm.load(url) } }
            }
            return true
        }
    }

    @State var iconDropTargeted = false

    var iconWell: some View {
        let img = vm.newIconPreview ?? vm.app?.icon ?? NSImage()
        return Image(nsImage: img)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(width: 48, height: 48)
            .padding(6)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(iconDropTargeted ? Color.accentColor : Color.secondary.opacity(0.3),
                                  style: StrokeStyle(lineWidth: 1.5, dash: [4]))
            )
            .onTapGesture { vm.chooseIcon() }
            .onDrop(of: [.fileURL], isTargeted: $iconDropTargeted) { providers in
                guard let p = providers.first else { return false }
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    if let url { Task { @MainActor in vm.setIcon(url) } }
                }
                return true
            }
            .help("Click or drop an image")
    }

    var form: some View {
        VStack(alignment: .leading, spacing: 12) {
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 10) {
                GridRow {
                    Text("New name").gridColumnAlignment(.trailing)
                    HStack(spacing: 6) {
                        TextField("", text: $vm.newName).textFieldStyle(.roundedBorder)
                        GenerateButton(help: "Generate a random name and bundle ID") { vm.randomize() }
                    }
                }
                GridRow {
                    Text("Bundle ID")
                    HStack(spacing: 6) {
                        TextField("", text: $vm.newBundleID).textFieldStyle(.roundedBorder)
                        // The name is already chosen, so only the ID is generated from it.
                        GenerateButton(help: "Generate a bundle ID for this name") {
                            vm.newBundleID = Identity.bundleID(for: vm.newName)
                        }
                    }
                }
                GridRow {
                    Text("Team ID")
                    HStack(spacing: 6) {
                        TextField("", text: $vm.newTeamID).textFieldStyle(.roundedBorder)
                        if !vm.signingIdentities.isEmpty {
                            Menu {
                                ForEach(vm.signingIdentities) { identity in
                                    Button("\(identity.teamID) — \(identity.name)") {
                                        vm.newTeamID = identity.teamID
                                    }
                                }
                            } label: {
                                Image(systemName: "signature")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .help("Choose an installed signing identity")
                        }
                    }
                }
                GridRow(alignment: .center) {
                    Text("Icon")
                    HStack(spacing: 10) {
                        iconWell
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Button("Choose image…") { vm.chooseIcon() }
                                if vm.newIcon != nil {
                                    Button("Keep current") { vm.newIcon = nil; vm.newIconPreview = nil }
                                }
                            }
                            Group {
                                if let icon = vm.newIcon { Text(icon.lastPathComponent) }
                                else { Text("PNG, JPEG, HEIC or ICNS. You can drop it on the square.") }
                            }
                                .font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                    }
                }
            }
            Toggle("Make a copy (keep the original untouched)", isOn: $vm.makeCopy)
            Toggle("Re-sign after changes (otherwise the app may not launch)", isOn: $vm.resign)
            Toggle("Remove quarantine", isOn: $vm.removeQuarantine)
            HStack {
                if let err = vm.validationError {
                    Text(err).font(.caption).foregroundStyle(.red)
                }
                Spacer()
                if vm.busy { ProgressView().controlSize(.small) }
                Button("Apply") { vm.apply() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(vm.busy || vm.validationError != nil)
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let vm = ViewModel()

    // Drop on the Dock icon / "Open With" in Finder. Also fires on a cold start.
    func application(_ application: NSApplication, open urls: [URL]) {
        vm.open(urls)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct AppRenamerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    var body: some Scene {
        // A single window: opened files go to it instead of spawning new ones.
        Window("App Renamer", id: "main") { ContentView(vm: delegate.vm) }
            .windowResizability(.contentSize)
    }
}
