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
