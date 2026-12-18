import AppKit
import ChatCore

/// Files and images attached to a chat message. They are copied to the server
/// when the message is sent, and the message names where they landed, so the
/// agent can open them with its own tools.
enum ChatAttachments {
    /// Larger than this and the copy is refused, with a pointer to Files.
    static let maxBytes = 200 * 1024 * 1024

    enum Failure: LocalizedError {
        case folder(String), tooLarge(String), unreadable(String), remote(String)
        var errorDescription: String? {
            switch self {
            case .folder(let n):
                return "\"\(n)\" is a folder. Attach files, or copy the folder in Files."
            case .tooLarge(let n):
                return "\"\(n)\" is over 200 MB. Copy it in Files instead."
            case .unreadable(let n): return "\"\(n)\" could not be read."
            case .remote(let s): return s.isEmpty ? "The server refused the file." : s
            }
        }
    }

    static let dragTypes: [NSPasteboard.PasteboardType] = [.fileURL, .png, .tiff]

    static func hasFiles(_ pb: NSPasteboard) -> Bool {
        let types = pb.types ?? []
        if types.contains(.fileURL) { return true }
        // a bare picture, such as a screenshot on the clipboard; copied text
        // from some apps carries a picture of itself too, and that stays text
        return !types.contains(.string) && (types.contains(.png) || types.contains(.tiff))
    }

    /// What a pasteboard holds that can be attached: files as they are, or a
    /// bare picture saved to a temporary PNG.
    static func urls(from pb: NSPasteboard) -> [URL]? {
        guard hasFiles(pb) else { return nil }
        if let urls = pb.readObjects(forClasses: [NSURL.self],
                                     options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            return urls
        }
        guard let data = ClipboardBridge.imageData(from: pb) else { return nil }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd-HHmmss"
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pasted-\(f.string(from: Date())).png")
        do { try data.write(to: url) } catch { return nil }
        return [url]
    }

    /// Copy the files to `~/.sshclaude/uploads/<time>/` on the server, one
    /// after another, and call back on the main queue with their remote paths.
    static func upload(_ urls: [URL], server: Server,
                       completion: @escaping (Result<[String], Error>) -> Void) {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        let folder = "\(f.string(from: Date()))-\(Int.random(in: 1000...9999))"

        // two files with one name must not land on top of each other
        var seen: [String: Int] = [:]
        let names: [String] = urls.map { url in
            let name = url.lastPathComponent
            seen[name, default: 0] += 1
            return seen[name]! == 1 ? name : "\(seen[name]!)-\(name)"
        }

        var paths: [String] = []
        func next(_ i: Int) {
            guard i < urls.count else { completion(.success(paths)); return }
            let url = urls[i], name = names[i]
            DispatchQueue.global(qos: .userInitiated).async {
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
                    DispatchQueue.main.async { completion(.failure(Failure.unreadable(name))) }
                    return
                }
                if isDir.boolValue {
                    DispatchQueue.main.async { completion(.failure(Failure.folder(name))) }
                    return
                }
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                if size > maxBytes {
                    DispatchQueue.main.async { completion(.failure(Failure.tooLarge(name))) }
                    return
                }
                guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
                    DispatchQueue.main.async { completion(.failure(Failure.unreadable(name))) }
                    return
                }
                if RemoteClaude.isWindows(server) {
                    windowsUpload(url, name: name, folder: folder, server: server) { result in
                        switch result {
                        case .failure(let e):
                            completion(.failure(Failure.remote(e.localizedDescription)))
                        case .success(let path):
                            paths.append(path)
                            next(i + 1)
                        }
                    }
                    return
                }
                let q = ShellQuote.quote(name)
                let script = "d=\"$HOME/.sshclaude/uploads/\(folder)\"; mkdir -p \"$d\" && "
                           + "cat > \"$d\"/\(q) && printf '%s' \"$d\"/\(q)"
                ChatSSH.run(server: server, command: script, input: data) { result in
                    switch result {
                    case .failure(let e):
                        completion(.failure(Failure.remote(e.localizedDescription)))
                    case .success(let out):
                        let path = out.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !path.isEmpty else {
                            completion(.failure(Failure.remote(""))); return
                        }
                        paths.append(path)
                        next(i + 1)
                    }
                }
            }
        }
        next(0)
    }

    /// sshd on Windows stalls on a large stdin, so a file goes there over sftp:
    /// make the folder, then `put` into it on the same shared connection.
    private static func windowsUpload(_ url: URL, name: String, folder: String, server: Server,
                                      completion: @escaping (Result<String, Error>) -> Void) {
        let make = PowerShell.utility(
            "$d=Join-Path $HOME \(PowerShell.quote(".sshclaude\\uploads\\" + folder));"
            + "[IO.Directory]::CreateDirectory($d)|Out-Null;[Console]::Out.Write($d)")
        ChatSSH.run(server: server, command: make) { made in
            let dir: String
            switch made {
            case .failure(let e): completion(.failure(e)); return
            case .success(let out):
                dir = out.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !dir.isEmpty else { completion(.failure(Failure.remote(""))); return }
            }
            let shared = AppModel.shared.settings.shareConnectionPerServer
            let args = ["-P", server.port]
                + RemoteExec.options(for: server, controlPath: RemoteExec.controlPath(for: server),
                                     master: shared)
                + ["-b", "-", server.target]
            let put = "put \(RemoteFiles.sftpQuote(url.path)) "
                + RemoteFiles.sftpQuote(PowerShell.slashPath(dir) + "/" + name) + "\n"
            RemoteExec.run(Tools.sftp, args: args, password: nil, input: Data(put.utf8)) { sent in
                completion(sent.map { _ in dir + "\\" + name })
            }
        }
    }

    /// The message as the agent gets it: what was typed, then where the files are.
    static func message(_ text: String, paths: [String]) -> String {
        let list = paths.map { "- \($0)" }.joined(separator: "\n")
        let head = paths.count == 1 ? "Attached file (on this server):"
                                    : "Attached files (on this server):"
        return text.isEmpty ? "\(head)\n\(list)" : "\(text)\n\n\(head)\n\(list)"
    }
}
