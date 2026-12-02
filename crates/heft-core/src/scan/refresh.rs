use std::{
    collections::{HashMap, HashSet},
    io,
    path::{Path, PathBuf},
    sync::Arc,
};

use super::{
    Control, NodeId, NodeKind, NodeStatus, ScanHandle, ScanOptions, ScanTree, check_cancelled,
    darwin::{self, Identity},
    display_path, normalize_root, run_scan, spawn_scan,
    tree::{LinkData, TreeBuilder},
};

/// Read the smallest indexed directories covering the dirty paths and return
/// a new snapshot. A missing path refreshes its nearest indexed parent.
/// Paths outside the snapshot are rejected.
pub fn rescan(tree: &ScanTree, paths: &[PathBuf], options: ScanOptions) -> io::Result<ScanTree> {
    refresh(tree, paths, options, &Control::default())
}

pub fn rescan_start(
    tree: Arc<ScanTree>,
    paths: Vec<PathBuf>,
    options: ScanOptions,
) -> io::Result<ScanHandle> {
    spawn_scan(move |control| refresh(&tree, &paths, options, control))
}

fn refresh(
    tree: &ScanTree,
    paths: &[PathBuf],
    options: ScanOptions,
    control: &Control,
) -> io::Result<ScanTree> {
    if paths.is_empty() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "at least one dirty path is required",
        ));
    }
    let _materialization = darwin::MaterializationGuard::new()?;
    let mut dirty = HashSet::new();
    for path in paths {
        check_cancelled(control)?;
        dirty.insert(resolve_dirty_directory(tree, path)?);
    }
    let mut targets = HashMap::new();
    let mut expected_devices = HashMap::new();
    for &id in &dirty {
        if ancestors(tree, id).any(|ancestor| dirty.contains(&ancestor)) {
            continue;
        }
        let path = tree.node_disk_path(id).unwrap();
        if tree.node_parent(id).is_some() {
            if let Some(device) = tree.owning_device(id) {
                expected_devices.insert(path.clone(), device);
            }
        }
        targets.insert(path, id);
    }
    let roots: Vec<_> = targets.keys().cloned().collect();
    let fresh = run_scan(&roots, options, control, &expected_devices)?;
    check_cancelled(control)?;
    let replacements = fresh
        .roots()
        .iter()
        .map(|&id| {
            let path = fresh.node_disk_path(id).unwrap();
            (targets[&path], id)
        })
        .collect::<HashMap<_, _>>();
    if replacements.len() != targets.len() {
        return Err(io::Error::other("a refresh root overlaps another root"));
    }
    merge(tree, &fresh, &replacements, control)
}

fn ancestors(tree: &ScanTree, id: NodeId) -> impl Iterator<Item = NodeId> + '_ {
    std::iter::successors(tree.node_parent(id), |&id| tree.node_parent(id))
}

fn resolve_dirty_directory(tree: &ScanTree, path: &Path) -> io::Result<NodeId> {
    let path = display_path(&normalize_root(path)?);
    let (mut id, remaining) = tree
        .roots()
        .iter()
        .filter_map(|&id| Some((id, path.strip_prefix(tree.node_path(id)?).ok()?)))
        .min_by_key(|(_, relative)| relative.components().count())
        .ok_or_else(|| {
            io::Error::new(
                io::ErrorKind::InvalidInput,
                "dirty path is outside the snapshot",
            )
        })?;

    for component in remaining.components() {
        let child = tree
            .child_ids(id)
            .find(|&child| tree.node_name(child) == Some(component.as_os_str()));
        let Some(child) = child else {
            break;
        };
        id = child;
    }

    // Refresh the parent of a removed directory, a file, or a mount boundary.
    // Root entries are kept even if an explicitly scanned path has disappeared.
    while let Some(parent) = tree.node_parent(id) {
        if tree.node_kind(id) == Some(NodeKind::Directory)
            && !matches!(
                tree.node_status(id),
                Some(NodeStatus::MountSkipped | NodeStatus::DuplicateDirectory)
            )
        {
            let disk_path = tree.node_disk_path(id).unwrap();
            match darwin::root_metadata(&disk_path) {
                Ok(metadata) if Some(metadata.identity.device) == tree.owning_device(id) => break,
                Err(error) if error.kind() != io::ErrorKind::NotFound => break,
                _ => (),
            }
        }
        id = parent;
    }
    Ok(id)
}

fn merge(
    old: &ScanTree,
    fresh: &ScanTree,
    replacements: &HashMap<NodeId, NodeId>,
    control: &Control,
) -> io::Result<ScanTree> {
    let mut link_data = old.links.clone();
    link_data.extend(
        fresh
            .links
            .iter()
            .map(|(&identity, &data)| (identity, data)),
    );
    if !old.links.is_empty() {
        // A cursor may observe a file whose link count fell to one. Its current
        // size and time still supersede the previous observation of that inode.
        for id in fresh
            .node_ids()
            .filter(|&id| fresh.node_kind(id) == Some(NodeKind::File))
        {
            check_cancelled(control)?;
            let entry = fresh.own_entry(id, fresh.owning_device(id));
            if let Some(identity) = entry.identity {
                if old.links.contains_key(&identity) && !fresh.links.contains_key(&identity) {
                    link_data.insert(identity, entry.into());
                }
            }
        }
    }

    let mut builder = TreeBuilder::default();
    let mut winners = HashMap::<Identity, (NodeId, LinkPriority)>::new();
    let mut dirs = HashSet::new();
    let mut pending = Vec::new();
    pending.extend(
        old.roots()
            .iter()
            .rev()
            .map(|&id| (id, None, old.owning_device(id), false)),
    );
    while let Some((source, parent, device, from_fresh)) = pending.pop() {
        check_cancelled(control)?;
        let replacement = (!from_fresh)
            .then(|| replacements.get(&source).copied())
            .flatten();
        let from_fresh = from_fresh || replacement.is_some();
        let source_tree = if from_fresh { fresh } else { old };
        let id = replacement.unwrap_or(source);
        let device = if replacement.is_some() {
            fresh.owning_device(id)
        } else {
            device
        };
        let mut entry = source_tree.own_entry(id, device);
        if entry.kind == NodeKind::Directory && entry.status == NodeStatus::Complete {
            if let Some(identity) = entry.identity {
                if !dirs.insert(identity) {
                    entry.status = NodeStatus::DuplicateDirectory;
                    entry.alloc_bytes = 0;
                    entry.apparent_bytes = 0;
                    entry.identity = None;
                }
            }
        }
        let name = source_tree.node_name(id).unwrap();
        let root = parent
            .is_none()
            .then(|| source_tree.node_disk_path(id).unwrap());
        let dest = builder.push(parent, name, entry, root)?;
        if entry.kind == NodeKind::File {
            if let Some(identity) = entry.identity {
                if let Some(&data) = link_data.get(&identity) {
                    let priority = LinkPriority::for_entry(from_fresh, entry.linked);
                    attribute_link(&mut builder, &mut winners, identity, data, dest, priority);
                }
            }
        }
        if entry.status != NodeStatus::DuplicateDirectory {
            pending.extend(
                source_tree
                    .child_ids(id)
                    .map(|child| (child, Some(dest), device, from_fresh)),
            );
        }
    }
    let tree = builder.finish();
    check_cancelled(control)?;
    Ok(tree)
}

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum LinkPriority {
    PreviouslyLinked,
    FreshWinner,
    RetainedWinner,
}

impl LinkPriority {
    fn for_entry(fresh: bool, linked: bool) -> Self {
        match (fresh, linked) {
            (_, true) => Self::PreviouslyLinked,
            (true, false) => Self::FreshWinner,
            (false, false) => Self::RetainedWinner,
        }
    }
}

fn attribute_link(
    builder: &mut TreeBuilder,
    winners: &mut HashMap<Identity, (NodeId, LinkPriority)>,
    identity: Identity,
    data: LinkData,
    id: NodeId,
    priority: LinkPriority,
) {
    let winner = winners.entry(identity).or_insert((id, priority));
    if priority > winner.1 {
        builder.apply_link(winner.0, identity, data, true);
        *winner = (id, priority);
    }
    builder.apply_link(id, identity, data, winner.0 != id);
}
