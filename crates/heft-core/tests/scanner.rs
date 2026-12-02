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
fn name_search_pages_keep_snapshot_order_and_count() {
    let fixture = tempfile::tempdir().unwrap();
    for index in 0..101 {
        fs::write(fixture.path().join(format!("artifact-{index:03}")), b"").unwrap();
    }
    fs::write(fixture.path().join("other"), b"").unwrap();
    let tree = scan(&[fixture.path().to_owned()], ScanOptions::default()).unwrap();

    let (first, count) = tree.search_names_page("ARTIFACT-", 100, 0);
    assert_eq!(first.len(), 100);
    assert_eq!(count, 101);
    assert_eq!(first, tree.search_names("ARTIFACT-", 100));
    let (last, count) = tree.search_names_page("ARTIFACT-", 100, 100);
    assert_eq!(last.len(), 1);
    assert_eq!(count, 101);
    assert_eq!(
        [first, last].concat(),
        tree.search_names("ARTIFACT-", usize::MAX)
    );
    for (limit, offset) in [(100, 101), (100, usize::MAX), (0, 0)] {
        let (empty, count) = tree.search_names_page("ARTIFACT-", limit, offset);
        assert!(empty.is_empty());
        assert_eq!(count, 101);
    }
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
    let tree = scan(std::slice::from_ref(&link), options).unwrap();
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

#[test]
fn subtree_refresh_preserves_hard_links_and_leaves_other_directories_untouched() {
    use std::sync::Arc;

    use heft_core::scan::{rescan, rescan_start};

    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let archive = root.join("archive");
    let staging = root.join("staging");
    fs::create_dir(&archive).unwrap();
    fs::create_dir(&staging).unwrap();
    let original = archive.join("original");
    let second = staging.join("copy");
    fs::write(&original, b"before").unwrap();

    let options = ScanOptions { threads: Some(2) };
    let snapshot = Arc::new(scan(&[root.to_owned()], options).unwrap());
    // This link did not exist, and the original had a link count of one when
    // first indexed. A link-count-only index would charge it twice now.
    fs::hard_link(&original, &second).unwrap();
    fs::write(&second, vec![0x42; 12 * 1024]).unwrap();
    fs::write(archive.join("outside-refresh"), b"still outside").unwrap();
    let expected = fs::metadata(&second).unwrap().blocks() * 512;

    let handle = rescan_start(
        snapshot.clone(),
        vec![second.clone(), staging.clone()],
        options,
    )
    .unwrap();
    let refreshed = handle.wait().unwrap();
    let kept = refreshed.search_names("original", 1).pop().unwrap();
    let added = refreshed.search_names("copy", 1).pop().unwrap();
    assert_eq!(snapshot.search_names("copy", 1).len(), 0);
    assert!(!kept.is_linked);
    assert!(added.is_linked);
    assert_eq!(kept.apparent_bytes, 12 * 1024);
    assert_eq!(kept.alloc_bytes, expected);
    assert_eq!(
        refreshed.node_alloc_bytes(refreshed.roots()[0]),
        Some(expected)
    );
    assert!(refreshed.search_names("outside-refresh", 1).is_empty());

    fs::remove_file(&original).unwrap();
    let refreshed = rescan(&refreshed, &[original], options).unwrap();
    assert!(refreshed.search_names("original", 1).is_empty());
    let last_link = refreshed.search_names("copy", 1).pop().unwrap();
    assert!(!last_link.is_linked);
    assert_eq!(last_link.alloc_bytes, expected);
    let full_scan = scan(&[root.to_owned()], options).unwrap();
    assert_eq!(
        refreshed.node_alloc_bytes(refreshed.roots()[0]),
        full_scan.node_alloc_bytes(full_scan.roots()[0])
    );

    fs::remove_file(second).unwrap();
    fs::remove_dir(&staging).unwrap();
    let refreshed = rescan(&refreshed, &[staging], options).unwrap();
    assert!(refreshed.search_names("staging", 1).is_empty());
    let error = rescan(
        &refreshed,
        &[Path::new("/Applications").to_owned()],
        options,
    )
    .err()
    .unwrap();
    assert_eq!(error.kind(), io::ErrorKind::InvalidInput);
}
