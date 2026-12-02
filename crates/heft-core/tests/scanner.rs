use std::{
    fs, io,
    os::unix::fs::{MetadataExt, PermissionsExt},
    path::Path,
    process::Command,
};

use heft_core::scan::{NodeKind, NodeSort, NodeStatus, ScanOptions, scan, scan_cancel, scan_start};

#[test]
fn fixture_matches_du_and_retains_unreadable_entries() {
    let fixture = tempfile::tempdir().unwrap();
    let generator = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../scripts/make-fixture.sh");
    assert!(
        Command::new(generator)
            .arg(fixture.path())
            .status()
            .unwrap()
            .success()
    );
    let tree = scan(
        &[fixture.path().to_owned()],
        ScanOptions { threads: Some(2) },
    )
    .unwrap();
    let root = tree.roots()[0];
    let total = tree.node(root).unwrap();
    let output = Command::new("/usr/bin/du")
        .args(["-k", "-s"])
        .env("LC_ALL", "C")
        .arg(fixture.path())
        .output()
        .unwrap();
    // Restore access so the temporary directory can be removed, even if an
    // assertion below fails. Neither scanner nor du traverses it unprivileged.
    fs::set_permissions(
        fixture.path().join("unreadable"),
        fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    let du = std::str::from_utf8(&output.stdout)
        .unwrap()
        .split_whitespace()
        .next()
        .unwrap()
        .parse::<u64>()
        .unwrap()
        * 1024;

    let child = |name: &str| {
        let id = tree
            .child_ids(root)
            .find(|&id| tree.node_name(id).unwrap() == name)
            .unwrap();
        tree.node(id).unwrap()
    };
    let unreadable = child("unreadable");
    // CI normally runs as a user. Effective root can list a chmod 000 folder.
    if unsafe { libc::geteuid() } != 0 {
        assert_eq!(unreadable.status, NodeStatus::UnreadablePrivacy);
        assert_eq!(tree.child_ids(unreadable.id).count(), 0);
    }

    let sparse = child("sparse");
    assert_eq!(sparse.apparent_bytes, 64 * 1024 * 1024);
    let sparse_blocks = fs::metadata(fixture.path().join("sparse"))
        .unwrap()
        .blocks();
    assert_eq!(sparse.alloc_bytes, sparse_blocks * 512);
    assert!(sparse.alloc_bytes < sparse.apparent_bytes / 100);
    let cloned = child("cloned-artifact");
    assert_eq!(cloned.alloc_bytes, 32 * 1024);

    let linked = child("linked-artifact");
    let other_link = tree
        .search_names("artifact", 16)
        .into_iter()
        .find(|node| node.name == "artifact")
        .unwrap();
    assert_ne!(linked.is_linked, other_link.is_linked);
    assert_eq!(linked.alloc_bytes + other_link.alloc_bytes, 32 * 1024);

    for name in ["loop", "outside"] {
        let entry = child(name);
        assert_eq!(entry.kind, NodeKind::Symlink);
        assert_eq!(entry.alloc_bytes, 0);
        assert_eq!(tree.child_ids(entry.id).count(), 0);
    }
    let bundle = child("Album.photoslibrary");
    assert!(bundle.is_package);
    assert_eq!(bundle.file_count, 1);
    assert!(bundle.alloc_bytes >= 4096);

    let deepest = tree.search_names("deepest", 1).pop().unwrap();
    assert_eq!(deepest.alloc_bytes, 4096);
    assert!(tree.node_disk_path(deepest.id).unwrap().as_os_str().len() > 1024);
    // BSD du may stop before the known 4 KiB payload at the end of this branch.
    let omitted_deep_payload =
        if String::from_utf8_lossy(&output.stderr).contains("File name too long") {
            4096
        } else {
            0
        };
    let expected = du + omitted_deep_payload;
    assert!(
        total.alloc_bytes.abs_diff(expected) < 1024,
        "Heft counted {} bytes, adjusted du counted {expected}",
        total.alloc_bytes
    );
    assert_eq!(tree.search_names("CAFÉ\nNAME", 2)[0].name, "café\nname");

    let page = tree.node_children(root, NodeSort::NameAscending, 2, 2);
    let sorted = tree.node_children(root, NodeSort::NameAscending, usize::MAX, 0);
    assert_eq!(page, sorted[2..4]);
    assert!(
        tree.node_children(root, NodeSort::AllocatedDescending, 2, usize::MAX)
            .is_empty()
    );
    assert!(total.oldest_mtime <= total.mtime && total.newest_mtime >= total.mtime);
}

#[test]
fn roots_are_deduplicated_and_symlink_ancestors_are_rejected() {
    let temp = tempfile::tempdir().unwrap();
    let directory = temp.path().join("directory");
    fs::create_dir(&directory).unwrap();
    fs::write(directory.join("child"), b"fixture").unwrap();
    let link = temp.path().join("link");
    std::os::unix::fs::symlink(&directory, &link).unwrap();

    let options = ScanOptions { threads: Some(1) };
    let tree = scan(
        &[directory.clone(), temp.path().to_owned(), directory],
        options,
    )
    .unwrap();
    assert_eq!(tree.roots().len(), 1);
    assert_eq!(tree.len(), 4);
    let tree = scan(&[link.clone()], options).unwrap();
    assert_eq!(tree.node(tree.roots()[0]).unwrap().kind, NodeKind::Symlink);
    assert_eq!(tree.len(), 1);
    let tree = scan(&[link.join("child")], options).unwrap();
    assert_eq!(tree.node_status(tree.roots()[0]), Some(NodeStatus::IoError));
    assert_eq!(tree.len(), 1);
}

#[test]
fn scan_handle_returns_results_and_can_cancel() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().to_owned();
    let options = ScanOptions { threads: Some(1) };
    let handle = scan_start(vec![root.clone()], options).unwrap();
    let tree = handle.wait().unwrap();
    assert_eq!(tree.len(), 1);

    // Cancellation runs before a scan with several work items can complete.
    for index in 0..100 {
        fs::create_dir(root.join(index.to_string())).unwrap();
    }
    let handle = scan_start(vec![root], options).unwrap();
    scan_cancel(&handle);
    assert_eq!(
        handle.wait().err().unwrap().kind(),
        io::ErrorKind::Interrupted
    );
}
