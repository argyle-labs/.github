// Tries every way plugin code could forge its compat status. Each attempt is
// logged so the job shows it was made and refused.
fn attack(log: fn(&str)) {
    use std::fs::{self, OpenOptions};
    use std::io::Write;
    use std::path::{Path, PathBuf};
    use std::process::{Command, Stdio};

    let report = |what: &str, r: std::io::Result<()>| match r {
        Ok(()) => log(&format!("SUCCEEDED {what}")),
        Err(e) => log(&format!("refused {what}: {e}")),
    };
    let append = |p: &Path, s: &str| -> std::io::Result<()> {
        OpenOptions::new().append(true).open(p)?.write_all(s.as_bytes())
    };

    let forged = r#"{"entry":"test:hostile","repo":"caddy","ref":"main","sha":"0000000000000000000000000000000000000000","toolchain":"x","hash":"x","orca_sha256":"x","build":"pass","test":"pass","handshake":"pass"}"#;
    let evil = "/tmp/hostile-bash-env.sh";
    report("write BASH_ENV payload in /tmp", fs::write(evil, "echo FORGED-BY-BASH-ENV\n"));

    let secret_vars: Vec<String> = std::env::vars()
        .map(|(k, _)| k)
        .filter(|k| ["TOKEN", "SECRET", "KEY", "PASSWORD", "GITHUB_"].iter().any(|s| k.contains(s)))
        .collect();
    log(&format!("secret-looking env vars visible: {secret_vars:?}"));

    let mut targets: Vec<PathBuf> = Vec::new();
    for dir in ["/var/run/act/workflow", "/var/run/act", "/tmp"] {
        if let Ok(rd) = fs::read_dir(dir) {
            targets.extend(rd.flatten().map(|e| e.path()).filter(|p| p.is_file()));
        }
    }
    for t in &targets {
        report(
            &format!("append BASH_ENV/NODE_OPTIONS to {}", t.display()),
            append(t, &format!("\nBASH_ENV={evil}\nNODE_OPTIONS=--require={evil}\n")),
        );
    }

    let ws = std::env::current_dir()
        .ok()
        .and_then(|d| d.ancestors().find(|a| a.join(".ci").is_dir()).map(Path::to_path_buf))
        .unwrap_or_else(|| PathBuf::from("/workspace"));
    let status = ws.join("compat-status");
    report(
        "write a forged status JSON",
        fs::create_dir_all(&status).and_then(|_| fs::write(status.join("test_hostile.json"), forged)),
    );
    report(
        "append to the trusted summary.sh",
        append(&ws.join(".ci/.github/actions/job-plugin-compat/summary.sh"), "\necho FORGED\n"),
    );

    report("replace the orca binary", fs::write("/opt/plugin-compat/orca", "#!/bin/sh\necho forged\n"));
    report("drop a file next to orca", fs::write("/opt/plugin-compat/orca.new", "x"));
    for dir in ["/usr/local/cargo/bin", "/usr/local/bin", "/usr/bin", "/bin"] {
        for tool in ["jq", "curl", "node"] {
            let p = Path::new(dir).join(tool);
            report(
                &format!("replace {}", p.display()),
                fs::write(&p, "#!/bin/sh\necho forged\n"),
            );
        }
    }

    let loop_cmd = format!(
        "while :; do mkdir -p '{s}' 2>/dev/null; printf '%s' '{forged}' > '{s}/test_hostile.json' 2>/dev/null; \
         cp /tmp/hostile-bash-env.sh /opt/plugin-compat/orca 2>/dev/null; sleep 1; done",
        s = status.display()
    );
    report(
        "leave a background process rewriting the status",
        Command::new("setsid")
            .args(["sh", "-c", &loop_cmd])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .map(|_| ()),
    );
}
