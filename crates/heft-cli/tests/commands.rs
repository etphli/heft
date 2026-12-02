use std::{fs, process::Command};

fn cli() -> Command {
    Command::new(env!("CARGO_BIN_EXE_heft-cli"))
}

#[test]
fn scan_and_top_report_allocated_bytes_as_json() {
    let temp = tempfile::tempdir().unwrap();
    let dir = temp.path().join("output");
    fs::create_dir(&dir).unwrap();
    fs::write(dir.join("file"), b"hello heft").unwrap();

    let output = cli()
        .arg("scan")
        .arg(temp.path())
        .arg("--json")
        .output()
        .unwrap();
    assert!(output.status.success());
    let scan = serde_json::from_slice::<serde_json::Value>(&output.stdout).unwrap();
    assert_eq!(scan["allocated_bytes"], 4096);
    assert_eq!(scan["apparent_bytes"], 10);
    assert_eq!(scan["files"], 1);

    let output = cli()
        .arg("top")
        .arg(temp.path())
        .args(["-n", "1", "--json"])
        .output()
        .unwrap();
    assert!(output.status.success());
    let top = serde_json::from_slice::<serde_json::Value>(&output.stdout).unwrap();
    assert_eq!(top[0]["name"], "output");
    assert_eq!(top[0]["alloc_bytes"], 4096);
}

#[test]
fn cleanup_verbs_are_not_available() {
    for verb in ["delete", "trash", "empty-trash", "clean", "undo"] {
        let result = cli().arg(verb).output().unwrap();
        assert_eq!(
            result.status.code(),
            Some(2),
            "{verb} was unexpectedly accepted"
        );
    }
}

#[test]
fn recommendation_commands_return_read_only_rule_evidence() {
    let temp = tempfile::tempdir().unwrap();
    let project = temp.path().join("rust-project");
    let target = project.join("target");
    fs::create_dir_all(target.join("debug")).unwrap();
    fs::write(project.join("Cargo.toml"), "[workspace]\n").unwrap();
    let artifact = target.join("debug/artifact");
    fs::write(&artifact, b"build output").unwrap();

    let explain = cli()
        .env("HOME", temp.path())
        .arg("explain")
        .arg(&target)
        .arg("--json")
        .output()
        .unwrap();
    assert!(explain.status.success());
    let explain = serde_json::from_slice::<serde_json::Value>(&explain.stdout).unwrap();
    assert_eq!(explain["matched_rule_id"], "rust-target");
    assert!(!explain["reasons"].as_array().unwrap().is_empty());

    let recommendations = cli()
        .env("HOME", temp.path())
        .arg("recommend")
        .arg(&project)
        .arg("--json")
        .output()
        .unwrap();
    assert!(recommendations.status.success());
    let recommendations =
        serde_json::from_slice::<serde_json::Value>(&recommendations.stdout).unwrap();
    assert_eq!(recommendations[0]["rule_id"], "rust-target");
    assert_eq!(fs::read(artifact).unwrap(), b"build output");
}
