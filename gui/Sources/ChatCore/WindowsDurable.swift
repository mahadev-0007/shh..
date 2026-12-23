import Foundation

/// What `DurableTransport` runs on a Windows server, which has no tmux.
///
/// The folder and its files are the same as on any other server. What differs
/// is who keeps Claude Code alive: a small PowerShell runner, started through
/// WMI so that it belongs to no ssh session and outlives all of them. It
/// copies new bytes of in.jsonl to Claude Code and Claude's output to
/// out.jsonl, and its process id in `pid` stands in for the tmux session.
enum WindowsDurable {
    /// Chat ids are UUIDs; anything else is dropped, since the id is written
    /// into scripts and paths.
    static func safe(_ chatID: String) -> String {
        chatID.lowercased().filter { $0.isHexDigit || $0 == "-" }
    }

    private static func head(_ chatID: String) -> String {
        "$ProgressPreference='SilentlyContinue';"
            + "$d=Join-Path $HOME '.sshclaude\\\(safe(chatID))';"
            + "$rw=[IO.FileShare]'ReadWrite,Delete';"
    }

    /// Opens a file of the chat as a raw stream in `$f`.
    private static func open(_ name: String, mode: String, access: String) -> String {
        "$f=New-Object IO.FileStream((Join-Path $d '\(name)'),"
            + "[IO.FileMode]::\(mode),[IO.FileAccess]::\(access),$rw,1);"
    }

    /// Moves `$f` past `$n` whole lines. Only newlines are looked for, so a
    /// megabyte of output costs a handful of calls, not a loop over bytes.
    private static let skipLines =
        "$b=New-Object byte[] 65536;"
        + "while($n -gt 0){$c=$f.Read($b,0,$b.Length);if($c -le 0){break};$i=0;"
        + "while($n -gt 0){$j=[Array]::IndexOf($b,[byte]10,$i,$c-$i);if($j -lt 0){break};$n--;$i=$j+1};"
        + "if($n -eq 0){[void]$f.Seek($i-$c,'Current')}};"

    /// True in `$alive` when the runner of this chat is still there. The
    /// command line is compared too, because Windows reuses process ids.
    private static func findRunner(_ chatID: String) -> String {
        "$id=0;try{$id=[int](Get-Content -LiteralPath (Join-Path $d 'pid') -ErrorAction Stop)}catch{};"
            + "$alive=$false;if($id -gt 0){$q=Get-CimInstance Win32_Process -Filter \"ProcessId=$id\";"
            + "if($q -and $q.CommandLine -like '*.sshclaude\\\(safe(chatID))\\run.ps1*'){$alive=$true}};"
    }

    /// The runner itself, saved as run.ps1 in the chat's folder.
    static func runner(chatID: String, launch: ClaudeLaunch) -> String {
        let inner = PowerShell.command(ClaudeCommand.windowsScript(launch))
        let args = inner.dropFirst("powershell ".count)
        return head(chatID) + "\n"
            + "$i=New-Object Diagnostics.ProcessStartInfo\n"
            + "$i.FileName='powershell.exe'\n"
            + "$i.Arguments='\(args)'\n"
            + "$i.UseShellExecute=$false;$i.CreateNoWindow=$true;$i.WorkingDirectory=$HOME\n"
            + "$i.RedirectStandardInput=$true;$i.RedirectStandardOutput=$true;$i.RedirectStandardError=$true\n"
            + open("out.jsonl", mode: "Append", access: "Write") + "$out=$f\n"
            + open("err.log", mode: "Create", access: "Write") + "$err=$f\n"
            + open("in.jsonl", mode: "Open", access: "Read") + "$in=$f\n"
            // where to start reading input from, fixed before this was started
            + "$k=0;try{$k=[long](Get-Content -LiteralPath (Join-Path $d 'start') -ErrorAction Stop)}catch{}\n"
            + "[void]$in.Seek($k,'Begin')\n"
            + "$u=New-Object Text.UTF8Encoding $false\n"
            + "$code=1\n"
            + "try{\n"
            + "$p=[Diagnostics.Process]::Start($i)\n"
            // raw bytes both ways: nothing here decodes or re-encodes a line
            + "$t1=$p.StandardOutput.BaseStream.CopyToAsync($out);$t2=$p.StandardError.BaseStream.CopyToAsync($err)\n"
            + "$s=$p.StandardInput.BaseStream;$b=New-Object byte[] 65536\n"
            + "while(-not $p.HasExited){$n=$in.Read($b,0,$b.Length);"
            + "if($n -gt 0){try{$s.Write($b,0,$n);$s.Flush()}catch{break}}else{Start-Sleep -Milliseconds 100}}\n"
            + "$p.WaitForExit();try{[void]$t1.Wait(5000);[void]$t2.Wait(5000)}catch{}\n"
            + "$code=$p.ExitCode\n"
            + "}catch{$m=$u.GetBytes($_.Exception.Message+\"`n\");$err.Write($m,0,$m.Length)}\n"
            + "$m=$u.GetBytes('{\"type\":\"shh_exit\",\"code\":'+$code+'}'+\"`n\");$out.Write($m,0,$m.Length)\n"
            + "$out.Close();$err.Close()\n"
            + "Remove-Item -LiteralPath (Join-Path $d 'pid') -Force -ErrorAction SilentlyContinue\n"
    }

    /// The command that runs a script arriving on stdin as base64. A script
    /// that carries the runner is too long for a cmd.exe command line.
    static let stdinCommand = PowerShell.command(
        PowerShell.prelude
        + "$s=[Console]::In.ReadToEnd();"
        + "Invoke-Expression ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($s)))")

    static func stdinPayload(_ script: String) -> Data {
        Data(Data(script.utf8).base64EncodedString().utf8)
    }

    /// Same contract as `DurableTransport.setupScript`: prints `lines=<n>` and
    /// `state=<attached|started|none|notmux|nodir|noclaude|error>`. `notmux`
    /// here means the runner could not be started detached.
    static func setupScript(chatID: String, launch: ClaudeLaunch, attachOnly: Bool) -> String {
        var s = head(chatID)
            + "try{[void](New-Item -ItemType Directory -Force -Path $d);"
            + "foreach($x in 'in.jsonl','out.jsonl'){$q=Join-Path $d $x;"
            + "if(-not(Test-Path -LiteralPath $q)){[IO.File]::WriteAllBytes($q,(New-Object byte[] 0))}}}"
            + "catch{'state=error';exit};"
            + open("out.jsonl", mode: "Open", access: "Read")
            + "$n=[int]::MaxValue;$t=$n;" + skipLines + "$f.Close();'lines='+($t-$n);"
            + findRunner(chatID)
            + "if($alive){'state=attached';exit};"
        if attachOnly { return s + "'state=none'" }
        let run = Data(runner(chatID: chatID, launch: launch).utf8).base64EncodedString()
        s += PowerShell.pathFallback
            + "if(-not(Test-Path -LiteralPath \(PowerShell.pathExpr(launch.projectDir)) -PathType Container))"
            + "{'state=nodir';exit};"
            + "if(-not(Get-Command claude -ErrorAction SilentlyContinue)){'state=noclaude';exit};"
            + "try{"
            + "[IO.File]::WriteAllText((Join-Path $d 'start'),"
            + "[string](Get-Item -LiteralPath (Join-Path $d 'in.jsonl')).Length);"
            // with a byte-order mark, or Windows PowerShell reads it as ANSI
            + "[IO.File]::WriteAllText((Join-Path $d 'run.ps1'),"
            + "[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('\(run)')),"
            + "(New-Object Text.UTF8Encoding $true));"
            // Read and run, not -File: a machine whose policy forbids script
            // files would refuse the runner, and -ExecutionPolicy can't
            // override a policy set by its administrator. The path stays on
            // the command line, which is how the runner is recognised.
            + "$rp=(Join-Path $d 'run.ps1').Replace(\"'\",\"''\");"
            + "$c='powershell.exe -NoLogo -NoProfile -NonInteractive -Command "
            + "\"Invoke-Expression ([IO.File]::ReadAllText('''+$rp+'''))\"';"
            // created by WMI, so it is no child of this ssh session
            + "$r=Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{CommandLine=$c};"
            + "if($r.ReturnValue -ne 0){'state=notmux';exit};"
            + "[IO.File]::WriteAllText((Join-Path $d 'pid'),[string]$r.ProcessId);'state=started'"
            + "}catch{'state=notmux'}"
        return s
    }

    /// `tail -n +<line>` of out.jsonl, following it or not.
    ///
    /// sshd on Windows leaves a command running when the connection goes, and
    /// a reader with nothing new to write would never find out. So it looks
    /// for the sshd it descends from and ends when that has gone.
    static func readCommand(chatID: String, fromLine: Int, follow: Bool) -> String {
        var s = head(chatID)
            + open("out.jsonl", mode: "Open", access: "Read")
            + "$n=\(max(fromLine - 1, 0));" + skipLines
            + "$o=[Console]::OpenStandardOutput();"
        if follow {
            s += "$g=$false;$w=0;$a=$PID;for($i=0;$i -lt 6;$i++){"
                + "$q=Get-CimInstance Win32_Process -Filter \"ProcessId=$a\";if(-not $q){break};"
                + "if($q.Name -eq 'sshd.exe'){$w=$a;break};$a=$q.ParentProcessId};"
                + "$z=0;while($true){$c=$f.Read($b,0,$b.Length);"
                + "if($c -gt 0){$o.Write($b,0,$c);$o.Flush();$z=0}"
                + "else{Start-Sleep -Milliseconds 100;$z++;"
                + "if($z -ge 30){$z=0;if($w -and -not(Get-Process -Id $w -ErrorAction SilentlyContinue)){exit};"
                // A runner that died without its last line (killed, refused
                // by the machine, a reboot) would leave the chat waiting for
                // ever. Say it ended, once, when nothing in the file does.
                + "if(-not $g){" + findRunner(chatID) + "if(-not $alive){$g=$true;"
                + "$e=$true;try{$h=New-Object IO.FileStream((Join-Path $d 'out.jsonl'),"
                + "[IO.FileMode]::Open,[IO.FileAccess]::Read,$rw);"
                + "$k=[int][Math]::Min(200,$h.Length);[void]$h.Seek(-$k,'End');$x=New-Object byte[] 200;"
                + "$r=$h.Read($x,0,$k);$h.Close();"
                + "if([Text.Encoding]::ASCII.GetString($x,0,$r).Contains('shh_exit')){$e=$false}}catch{};"
                // into the file, so the line is counted like any other
                + "if($e){try{$m=[Text.Encoding]::ASCII.GetBytes('{\"type\":\"shh_exit\",\"code\":1}'+\"`n\");"
                + "$h=New-Object IO.FileStream((Join-Path $d 'out.jsonl'),"
                + "[IO.FileMode]::Append,[IO.FileAccess]::Write,$rw);$h.Write($m,0,$m.Length);$h.Close()}catch{}}"
                + "}}}}}"
        } else {
            s += "while(($c=$f.Read($b,0,$b.Length)) -gt 0){$o.Write($b,0,$c)};$o.Flush()"
        }
        return PowerShell.command(s)
    }

    /// Append stdin to in.jsonl.
    static func appendCommand(chatID: String) -> String {
        PowerShell.command(head(chatID)
            + open("in.jsonl", mode: "Append", access: "Write")
            + "[Console]::OpenStandardInput().CopyTo($f);$f.Close()")
    }

    /// Stop the runner and everything under it.
    static func killCommand(chatID: String) -> String {
        PowerShell.command(head(chatID) + findRunner(chatID)
            + "if($alive){taskkill /PID $id /T /F 2>&1|Out-Null};"
            + "Remove-Item -LiteralPath (Join-Path $d 'pid') -Force -ErrorAction SilentlyContinue")
    }

    /// The last lines Claude Code wrote to stderr.
    static func errorTailCommand(chatID: String) -> String {
        PowerShell.command(PowerShell.prelude + head(chatID)
            + "Get-Content -LiteralPath (Join-Path $d 'err.log') -Tail 4 -Encoding UTF8 "
            + "-ErrorAction SilentlyContinue")
    }
}
