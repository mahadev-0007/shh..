import ChatCore
import Foundation

/// Directory listings from a Windows server.
///
/// Paths are spelled the way sftp spells them, `/C:/Users/me`, so the browser
/// can treat them like any other path: the parent of `/C:/Users` is `/C:`, and
/// the parent of that is `/`, which lists the drives.
enum WindowsFS {
    /// Prints the resolved folder, then one `mode|size|mtime|flags|name` line
    /// per entry. Flags are letters: d directory, l link, h hidden. A folder
    /// that can't be opened prints `shh:nodir` instead.
    static func listCommand(path: String) -> String {
        if path == "/" {
            return PowerShell.utility(
                "'/';[IO.DriveInfo]::GetDrives()|?{$_.IsReady}|"
                + "%{'d-----|0|0|d|'+$_.Name.Substring(0,2)}")
        }
        return PowerShell.utility(
            "try{Set-Location -LiteralPath \(PowerShell.pathExpr(path))}catch{'shh:nodir';exit 0};"
            + "(Get-Location).ProviderPath;$e=[datetime]'1970-01-01';"
            + "foreach($i in Get-ChildItem -Force -LiteralPath .){"
            + "$f='';$s=0;if($i.PSIsContainer){$f+='d'}else{$s=$i.Length};"
            + "if($i.Attributes -band 1024){$f+='l'};if($i.Attributes -band 2){$f+='h'};"
            + "'{0}|{1}|{2}|{3}|{4}' -f $i.Mode,$s,"
            + "[long]($i.LastWriteTimeUtc-$e).TotalSeconds,$f,$i.Name}")
    }

    static func parse(_ out: String, requested: String) -> Result<RemoteFiles.Listing, Error> {
        var lines = PowerShell.clean(out).components(separatedBy: "\n")
        guard let first = lines.first, !first.isEmpty, first != "shh:nodir" else {
            return .failure(RemoteExec.RemoteError.notADirectory(requested))
        }
        lines.removeFirst()
        var entries: [RemoteEntry] = []
        for line in lines where !line.isEmpty {
            let parts = line.split(separator: "|", maxSplits: 4, omittingEmptySubsequences: false)
            guard parts.count == 5 else { continue }
            let flags = parts[3]
            entries.append(RemoteEntry(
                name: String(parts[4]),
                isDir: flags.contains("d"),
                isLink: flags.contains("l"),
                size: Int64(parts[1]) ?? 0,
                modified: Date(timeIntervalSince1970: TimeInterval(Int64(parts[2]) ?? 0)),
                mode: String(parts[0]),
                hiddenAttribute: flags.contains("h")))
        }
        entries.sort {
            if $0.isDir != $1.isDir { return $0.isDir }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        return .success(RemoteFiles.Listing(path: PowerShell.slashPath(first), entries: entries))
    }

    /// Characters Windows refuses in a file name.
    static func isValidName(_ name: String) -> Bool {
        !name.contains(where: { "\\/:*?\"<>|".contains($0) }) && !name.hasSuffix(".")
    }
}
