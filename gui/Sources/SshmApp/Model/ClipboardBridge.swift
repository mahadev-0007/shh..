import AppKit
import ChatCore

/// Sends an image to the server over a live session's control socket and hands
/// back the remote path.
///
/// Deliberately *not* a clipboard watcher. The bash version polls the pasteboard
/// and overwrites it with the remote path the moment any image appears, which
/// quietly destroys your local copy/paste — copy a PNG in Finder to paste
/// somewhere else and you get a server path instead. Here the upload happens
/// only when you paste or drop into a session, and the system clipboard is
/// never written to at all: the path goes straight into the terminal, which is
/// where you wanted it anyway.
enum ClipboardBridge {

    enum Failure: LocalizedError {
        case noImage
        case encodeFailed
        case uploadFailed(String)

        var errorDescription: String? {
            switch self {
            case .noImage:       return "There is no image on the clipboard."
            case .encodeFailed:  return "That image could not be converted to PNG."
            case .uploadFailed(let s):
                return s.isEmpty ? "The upload failed." : s
            }
        }
    }

    /// PNG bytes for whatever is on a pasteboard, if it holds an image at all.
    ///
    /// A file URL only counts when it actually points at an image — copying a
    /// PDF or a folder in Finder must not look like an image to us.
    static func imageData(from pb: NSPasteboard) -> Data? {
        if let urls = pb.readObjects(forClasses: [NSURL.self],
                                     options: [.urlReadingFileURLsOnly: true]) as? [URL],
           let url = urls.first,
           ["png", "jpg", "jpeg", "gif", "heic", "tiff", "webp", "bmp"]
               .contains(url.pathExtension.lowercased()),
           let img = NSImage(contentsOf: url) {
            return png(from: img)
        }
        // raw pixels: a screenshot taken straight to the clipboard
        for type in [NSPasteboard.PasteboardType.png,
                     NSPasteboard.PasteboardType.tiff] {
            if let d = pb.data(forType: type) {
                if type == .png { return d }
                if let img = NSImage(data: d) { return png(from: img) }
            }
        }
        return nil
    }

    static func hasImage(_ pb: NSPasteboard) -> Bool {
        // cheap check first: don't decode anything just to answer "is it text?"
        let types = pb.types ?? []
        if types.contains(.png) || types.contains(.tiff) { return true }
        guard let urls = pb.readObjects(forClasses: [NSURL.self],
                                        options: [.urlReadingFileURLsOnly: true]) as? [URL],
              let url = urls.first else { return false }
        return ["png", "jpg", "jpeg", "gif", "heic", "tiff", "webp", "bmp"]
            .contains(url.pathExtension.lowercased())
    }

    private static func png(from image: NSImage) -> Data? {
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }

    /// How an upload reaches the server: over the session's connection when
    /// that is there to share, and otherwise by opening one with the server's
    /// own key or password, which the sftp step that follows then rides (sftp
    /// in batch mode can't answer a password prompt itself). Sharing only,
    /// with nothing to log in with, failed with "Permission denied" beside a
    /// working session whenever the session's connection could not be shared.
    private static func reach(_ server: Server, controlPath: String) -> [String] {
        RemoteExec.options(for: server, controlPath: controlPath, master: true)
    }

    /// Upload PNG bytes and call back on the main queue with the remote path.
    ///
    /// Rides the session's existing control socket, so there is normally no
    /// second handshake and no second password prompt.
    static func upload(_ data: Data, controlPath: String, server: Server,
                       windows: Bool = false,
                       completion: @escaping (Result<String, Error>) -> Void) {
        let name = "clip-\(Self.stamp()).png"
        if windows {
            // sshd on Windows stalls on a large stdin, so the picture goes up
            // as a file over sftp instead of down a pipe
            let local = FileManager.default.temporaryDirectory.appendingPathComponent(name)
            do { try data.write(to: local) } catch { completion(.failure(error)); return }
            windowsUpload([local], folder: nil, controlPath: controlPath, server: server) {
                try? FileManager.default.removeItem(at: local)
                completion($0.flatMap { paths in
                    paths.first.map { .success($0) } ?? .failure(Failure.uploadFailed(""))
                })
            }
            return
        }
        let script = "d=${XDG_CACHE_HOME:-$HOME/.cache}/sshm-clip; mkdir -p \"$d\" && "
                   + "cat > \"$d/\(name)\" && printf '%s' \"$d/\(name)\""

        RemoteExec.run(Tools.ssh, args: ["-p", server.port] + reach(server, controlPath: controlPath)
                                        + [server.target, script],
                       password: server.password, input: data) { result in
            switch result {
            case .success(let path):
                let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
                completion(trimmed.isEmpty ? .failure(Failure.uploadFailed("")) : .success(trimmed))
            case .failure(let e):
                completion(.failure(Failure.uploadFailed(e.localizedDescription)))
            }
        }
    }

    // MARK: - files

    private static let imageExtensions: Set<String> =
        ["png", "jpg", "jpeg", "gif", "heic", "tiff", "webp", "bmp"]

    /// Local files on a pasteboard that should go up as files rather than as an
    /// image. A single image file keeps the image path (it is normalized to
    /// PNG, which every agent can read); anything else — a PDF, a folder,
    /// several files at once — is sent as-is.
    ///
    /// Checked before `hasImage`: Finder puts the file's *icon* on the
    /// pasteboard as TIFF next to the URL, so copying a PDF would otherwise
    /// upload a picture of a PDF icon.
    static func fileURLs(from pb: NSPasteboard) -> [URL]? {
        guard let urls = pb.readObjects(forClasses: [NSURL.self],
                                        options: [.urlReadingFileURLsOnly: true]) as? [URL],
              !urls.isEmpty else { return nil }
        if urls.count == 1, imageExtensions.contains(urls[0].pathExtension.lowercased()) {
            return nil
        }
        return urls
    }

    /// Upload local files or folders over sftp and call back on the main queue
    /// with their remote paths, in the order given.
    ///
    /// Each drop gets a directory of its own so the original names survive and
    /// two drops of `notes.txt` can't overwrite each other.
    static func upload(files urls: [URL], controlPath: String, server: Server,
                       windows: Bool = false,
                       completion: @escaping (Result<[String], Error>) -> Void) {
        if windows {
            windowsUpload(urls, folder: "drop-\(Self.stamp())", controlPath: controlPath,
                          server: server, completion: completion)
            return
        }
        let script = "d=${XDG_CACHE_HOME:-$HOME/.cache}/sshm-clip/drop-\(Self.stamp()); "
                   + "mkdir -p \"$d\" && printf '%s' \"$d\""
        let mux = reach(server, controlPath: controlPath)
        let target = server.target

        RemoteExec.run(Tools.ssh, args: ["-p", server.port] + mux + [target, script],
                       password: server.password) { made in
            let dir: String
            switch made {
            case .failure(let e): completion(.failure(e)); return
            case .success(let out):
                dir = out.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !dir.isEmpty else { completion(.failure(Failure.uploadFailed(""))); return }
            }
            let remote = urls.map { RemoteFiles.join(dir, $0.lastPathComponent) }
            copy(urls, into: dir, legacy: nil, server: server, options: mux) { sent in
                completion(sent.map { _ in remote })
            }
        }
    }

    /// Copy local files or folders into a folder on the server with scp.
    ///
    /// scp and not `sftp -b`: batch mode switches password login off, so sftp
    /// worked only while it could share a connection. On a server that won't
    /// share one, scp can still log in with the saved password or key.
    ///
    /// `legacy` is the same folder spelt for the older scp protocol, tried
    /// when the first attempt fails, for servers without an sftp service.
    private static func copy(_ urls: [URL], into dir: String, legacy: String?,
                             server: Server, options: [String],
                             completion: @escaping (Result<Void, Error>) -> Void) {
        let base = ["-r", "-P", server.port] + options + ["-o", "LogLevel=ERROR"]
        let files = urls.map(\.path)
        let dest = "\(server.target):\(dir)/"
        RemoteExec.run(Tools.scp, args: base + files + [dest], password: server.password) { sent in
            guard case .failure = sent, let legacy else {
                completion(sent.map { _ in () }); return
            }
            RemoteExec.run(Tools.scp, args: ["-O"] + base + files + ["\(server.target):\(legacy)/"],
                           password: server.password) { again in
                // the first failure is the one worth reading if both fail
                if case .success = again { completion(.success(())) }
                else { completion(sent.map { _ in () }) }
            }
        }
    }

    /// Paths as they should be typed into a shell or an agent prompt: bare when
    /// that is unambiguous, single-quoted when a space or metacharacter would
    /// split or expand them.
    static func typed(_ paths: [String], windows: Bool = false) -> String {
        if windows {
            // PowerShell and cmd.exe both take double quotes; a Windows file
            // name can't contain one
            return paths.map { $0.contains(" ") ? "\"\($0)\"" : $0 }.joined(separator: " ")
        }
        let plain = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/._-+,@%:=")
        return paths.map {
            $0.unicodeScalars.allSatisfy(plain.contains) ? $0 : Shell.quote($0)
        }.joined(separator: " ")
    }

    /// Make `~\.cache\sshm-clip[\<folder>]` on a Windows server, then send the
    /// files there over sftp. Calls back with their paths as Windows spells them.
    private static func windowsUpload(_ urls: [URL], folder: String?, controlPath: String,
                                      server: Server,
                                      completion: @escaping (Result<[String], Error>) -> Void) {
        let sub = ".cache\\sshm-clip" + (folder.map { "\\" + $0 } ?? "")
        let script = PowerShell.utility(
            "$d=Join-Path $HOME \(PowerShell.quote(sub));"
            + "[IO.Directory]::CreateDirectory($d)|Out-Null;[Console]::Out.Write($d)")
        let mux = reach(server, controlPath: controlPath)
        let target = server.target
        RemoteExec.run(Tools.ssh, args: ["-p", server.port] + mux + [target, script],
                       password: server.password) { made in
            let dir: String
            switch made {
            case .failure(let e): completion(.failure(e)); return
            case .success(let out):
                dir = out.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !dir.isEmpty else { completion(.failure(Failure.uploadFailed(""))); return }
            }
            let slashed = PowerShell.slashPath(dir)
            copy(urls, into: slashed, legacy: String(slashed.dropFirst()),
                 server: server, options: mux) { sent in
                completion(sent.map { _ in urls.map { dir + "\\" + $0.lastPathComponent } })
            }
        }
    }

    private static func stamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        return "\(f.string(from: Date()))-\(Int.random(in: 1000...9999))"
    }
}
