use std::path::Path;

#[cfg(unix)]
pub fn which(name: &str) -> Option<String> {
    use std::os::unix::fs::PermissionsExt;
    let path = std::env::var("PATH").unwrap_or_default();
    let dirs = path
        .split(':')
        .chain(["/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/snap/bin"]);
    for d in dirs {
        if d.is_empty() {
            continue;
        }
        let p = Path::new(d).join(name);
        if let Ok(m) = std::fs::metadata(&p) {
            if m.is_file() && m.permissions().mode() & 0o111 != 0 {
                return Some(p.to_string_lossy().into_owned());
            }
        }
    }
    None
}

/// `name` without its `.exe`. Looks on PATH, then where Windows keeps its own
/// OpenSSH and where Git for Windows keeps the one it ships.
#[cfg(not(unix))]
pub fn which(name: &str) -> Option<String> {
    let exe = format!("{name}.exe");
    let path = std::env::var("PATH").unwrap_or_default();
    let mut dirs: Vec<std::path::PathBuf> =
        path.split(';').filter(|d| !d.is_empty()).map(std::path::PathBuf::from).collect();
    if let Ok(root) = std::env::var("SystemRoot") {
        // a 32-bit process is redirected away from System32; Sysnative is the
        // way back to the real one
        dirs.push(Path::new(&root).join("System32").join("OpenSSH"));
        dirs.push(Path::new(&root).join("Sysnative").join("OpenSSH"));
    }
    for key in ["ProgramFiles", "ProgramW6432"] {
        if let Ok(pf) = std::env::var(key) {
            dirs.push(Path::new(&pf).join("OpenSSH"));
            dirs.push(Path::new(&pf).join("Git").join("usr").join("bin"));
        }
    }
    dirs.into_iter()
        .map(|d| d.join(&exe))
        .find(|p| p.is_file())
        .map(|p| p.to_string_lossy().into_owned())
}

#[cfg(unix)]
fn fallback(name: &str) -> String {
    format!("/usr/bin/{name}")
}
#[cfg(not(unix))]
fn fallback(name: &str) -> String {
    format!("{name}.exe")
}

pub fn ssh() -> String {
    which("ssh").unwrap_or_else(|| fallback("ssh"))
}
pub fn sftp() -> String {
    which("sftp").unwrap_or_else(|| fallback("sftp"))
}
pub fn sshpass() -> Option<String> {
    which("sshpass")
}
