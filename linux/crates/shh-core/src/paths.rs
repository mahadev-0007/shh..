use std::path::PathBuf;

#[cfg(unix)]
pub fn home() -> PathBuf {
    PathBuf::from(std::env::var("HOME").unwrap_or_else(|_| "/".into()))
}

/// Windows has no HOME unless a Unix-style shell set one; the profile
/// directory is what `~` means to its ssh.
#[cfg(not(unix))]
pub fn home() -> PathBuf {
    for key in ["USERPROFILE", "HOME"] {
        if let Ok(v) = std::env::var(key) {
            if !v.is_empty() {
                return PathBuf::from(v);
            }
        }
    }
    PathBuf::from("C:\\")
}

/// `$XDG_CONFIG_HOME/sshm`, the directory the bash TUI defines.
///
/// On Windows that is still the answer when it already exists (Git Bash or
/// WSL-style setups that run `sshm`), and `%APPDATA%\sshm` otherwise.
pub fn config_dir() -> PathBuf {
    if let Ok(v) = std::env::var("XDG_CONFIG_HOME") {
        if !v.is_empty() {
            return PathBuf::from(v).join("sshm");
        }
    }
    let unix_style = home().join(".config").join("sshm");
    #[cfg(not(unix))]
    {
        if !unix_style.exists() {
            if let Ok(v) = std::env::var("APPDATA") {
                if !v.is_empty() {
                    return PathBuf::from(v).join("sshm");
                }
            }
        }
    }
    unix_style
}

/// Create a directory only its owner can enter. On Windows the profile's own
/// access list already keeps other users out, so there is no mode to set.
pub fn create_private_dir(d: &std::path::Path) -> std::io::Result<()> {
    let mut b = std::fs::DirBuilder::new();
    b.recursive(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        b.mode(0o700);
    }
    b.create(d)
}

pub fn ensure_dir() {
    let d = config_dir();
    if !d.exists() {
        let _ = create_private_dir(&d);
    }
}

/// An identity file path as ssh should be given it. Unix sshs expand a leading
/// `~` themselves, so there it is passed through untouched; on Windows it is
/// expanded here, against the profile directory.
pub fn identity_path(path: &str) -> String {
    #[cfg(not(unix))]
    {
        if path == "~" {
            return home().to_string_lossy().into_owned();
        }
        if let Some(rest) = path.strip_prefix("~/").or_else(|| path.strip_prefix("~\\")) {
            return home().join(rest).to_string_lossy().into_owned();
        }
    }
    path.to_string()
}

/// Where authorized_keys / known_hosts are edited. Overridable for tests.
pub fn ssh_dir() -> PathBuf {
    match std::env::var("SSHM_SSH_DIR") {
        Ok(v) if !v.is_empty() => PathBuf::from(v),
        _ => home().join(".ssh"),
    }
}
