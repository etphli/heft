use std::ffi::OsStr;
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::{cmp::Ordering, collections::HashMap};
use std::{
    hash::{BuildHasher, RandomState},
    io,
};

use hashbrown::HashTable;
use serde::Serialize;
use unicode_normalization::UnicodeNormalization;

use super::{DATA_VOLUME, darwin::Identity};

/// A node's index in one scan. IDs are valid only for that snapshot.
pub type NodeId = u32;
pub(super) const NO_NODE: NodeId = NodeId::MAX;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
#[repr(u8)]
pub enum NodeKind {
    Directory,
    File,
    Symlink,
    Other,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
#[repr(u8)]
pub enum NodeStatus {
    Complete,
    UnreadablePrivacy,
    IoError,
    MountSkipped,
    DuplicateDirectory,
}

impl NodeStatus {
    pub fn is_error(self) -> bool {
        matches!(self, Self::UnreadablePrivacy | Self::IoError)
    }

    pub(super) fn from_error(error: &io::Error) -> Self {
        match error.kind() {
            io::ErrorKind::PermissionDenied => Self::UnreadablePrivacy,
            _ => Self::IoError,
        }
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum NodeSort {
    #[default]
    AllocatedDescending,
    ApparentDescending,
    NewestFirst,
    NameAscending,
}

/// Sizes and counts include known descendants. Timestamps are Unix seconds.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct NodeSummary {
    pub id: NodeId,
    pub parent: Option<NodeId>,
    pub name: String,
    pub kind: NodeKind,
    pub status: NodeStatus,
    pub alloc_bytes: u64,
    pub apparent_bytes: u64,
    pub file_count: u64,
    pub mtime: i64,
    pub newest_mtime: i64,
    pub oldest_mtime: i64,
    pub is_linked: bool,
    pub is_dataless: bool,
    pub is_package: bool,
}

const LINKED: u8 = 1;
const DATALESS: u8 = 2;
const PACKAGE: u8 = 4;

#[derive(Clone, Copy, Debug)]
pub(super) struct Entry {
    pub identity: Option<Identity>,
    pub kind: NodeKind,
    pub status: NodeStatus,
    pub alloc_bytes: u64,
    pub apparent_bytes: u64,
    pub mtime: i64,
    pub linked: bool,
    pub dataless: bool,
}

#[derive(Clone, Copy)]
struct Node {
    alloc: u64,
    apparent: u64,
    mtime: i64,
    name_or_directory: u32,
    parent: NodeId,
    sibling: NodeId,
    kind: NodeKind,
    status: NodeStatus,
    flags: u8,
}

const _: () = assert!(size_of::<Node>() <= 40);

struct Directory {
    name: u32,
    child: NodeId,
    stats: Stats,
}

#[derive(Clone, Copy)]
pub(super) struct LinkData {
    alloc_bytes: u64,
    apparent_bytes: u64,
    mtime: i64,
    dataless: bool,
}

impl From<Entry> for LinkData {
    fn from(entry: Entry) -> Self {
        Self {
            alloc_bytes: entry.alloc_bytes,
            apparent_bytes: entry.apparent_bytes,
            mtime: entry.mtime,
            dataless: entry.dataless,
        }
    }
}

#[derive(Clone, Copy)]
struct Stats {
    files: u64,
    newest: i64,
    oldest: i64,
}

impl Stats {
    fn include(&mut self, other: Self) {
        self.files += other.files;
        if other.newest != i64::MIN {
            self.newest = self.newest.max(other.newest);
            self.oldest = self.oldest.min(other.oldest);
        }
    }
}

#[derive(Default)]
struct Names {
    bytes: Vec<u8>,
}

impl Names {
    fn get(&self, offset: u32) -> &OsStr {
        let offset = offset as usize;
        let length = u16::from_ne_bytes(self.bytes[offset..offset + 2].try_into().unwrap());
        OsStr::from_bytes(&self.bytes[offset + 2..offset + 2 + length as usize])
    }
}

#[derive(Default)]
pub(super) struct TreeBuilder {
    pub tree: ScanTree,
    interned: HashTable<u32>,
    hasher: RandomState,
}

impl TreeBuilder {
    fn intern(&mut self, name: &OsStr) -> io::Result<u32> {
        let hash = self.hasher.hash_one(name);
        if let Some(&offset) = self
            .interned
            .find(hash, |&offset| self.tree.names.get(offset) == name)
        {
            return Ok(offset);
        }
        let name = name.as_bytes();
        let length = u16::try_from(name.len()).map_err(io::Error::other)?;
        let offset = u32::try_from(self.tree.names.bytes.len()).map_err(io::Error::other)?;
        self.tree
            .names
            .bytes
            .extend_from_slice(&length.to_ne_bytes());
        self.tree.names.bytes.extend_from_slice(name);
        self.interned.insert_unique(hash, offset, |&offset| {
            self.hasher.hash_one(self.tree.names.get(offset))
        });
        Ok(offset)
    }

    pub fn push(
        &mut self,
        parent: Option<NodeId>,
        name: &OsStr,
        entry: Entry,
        root_path: Option<PathBuf>,
    ) -> io::Result<NodeId> {
        let id = u32::try_from(self.tree.nodes.len())
            .ok()
            .filter(|&id| id != NO_NODE)
            .ok_or_else(|| io::Error::other("node index is full"))?;
        let is_package = entry.kind == NodeKind::Directory && is_package(name);
        let name = self.intern(name)?;
        let kind = entry.kind;
        let status = entry.status;
        let mut flags = 0;
        if entry.linked {
            flags |= LINKED;
        }
        if entry.dataless {
            flags |= DATALESS;
        }
        if is_package {
            flags |= PACKAGE;
        }
        let name_or_directory = if kind == NodeKind::Directory {
            let index = self.tree.directories.len() as u32;
            self.tree.directories.push(Directory {
                name,
                child: NO_NODE,
                stats: leaf_stats(kind, status, entry.mtime),
            });
            index
        } else {
            name
        };
        let sibling = if let Some(parent) = parent {
            let node = &self.tree.nodes[parent as usize];
            debug_assert_eq!(node.kind, NodeKind::Directory);
            let directory = &mut self.tree.directories[node.name_or_directory as usize];
            std::mem::replace(&mut directory.child, id)
        } else {
            self.tree.roots.push(id);
            self.tree
                .root_paths
                .push(root_path.expect("root has a path"));
            self.tree
                .root_devices
                .push(entry.identity.map(|identity| identity.device));
            NO_NODE
        };
        self.tree
            .inodes
            .push(entry.identity.map_or(0, |identity| identity.inode));
        self.tree.nodes.push(Node {
            alloc: entry.alloc_bytes,
            apparent: entry.apparent_bytes,
            mtime: entry.mtime,
            name_or_directory,
            parent: parent.unwrap_or(NO_NODE),
            sibling,
            kind,
            status,
            flags,
        });
        Ok(id)
    }

    pub fn record_error(&mut self, id: NodeId, status: NodeStatus) {
        self.tree.nodes[id as usize].status = status;
    }

    pub fn observe_link(&mut self, identity: Identity, entry: Entry) -> bool {
        use std::collections::hash_map::Entry as Slot;
        match self.tree.links.entry(identity) {
            Slot::Occupied(_) => false,
            Slot::Vacant(slot) => {
                slot.insert(entry.into());
                true
            }
        }
    }

    pub fn apply_link(&mut self, id: NodeId, identity: Identity, data: LinkData, linked: bool) {
        self.tree.links.insert(identity, data);
        let node = &mut self.tree.nodes[id as usize];
        node.alloc = if linked { 0 } else { data.alloc_bytes };
        node.apparent = data.apparent_bytes;
        node.mtime = data.mtime;
        node.flags &= !(LINKED | DATALESS);
        node.flags |= (u8::from(linked) * LINKED) | (u8::from(data.dataless) * DATALESS);
    }

    pub fn finish(mut self) -> ScanTree {
        for id in (0..self.tree.nodes.len()).rev() {
            let node = self.tree.nodes[id];
            if node.parent == NO_NODE {
                continue;
            }
            let stats = self.tree.stats(&node);
            let parent = &mut self.tree.nodes[node.parent as usize];
            parent.alloc = parent.alloc.saturating_add(node.alloc);
            parent.apparent = parent.apparent.saturating_add(node.apparent);
            self.tree.directories[parent.name_or_directory as usize]
                .stats
                .include(stats);
        }
        self.tree
    }
}

fn leaf_stats(kind: NodeKind, status: NodeStatus, mtime: i64) -> Stats {
    // A failed metadata read has no timestamp. A directory can still have
    // a known timestamp if its metadata was read before enumeration failed.
    let has_time = mtime != 0 || status == NodeStatus::Complete;
    Stats {
        files: u64::from(kind == NodeKind::File),
        newest: if has_time { mtime } else { i64::MIN },
        oldest: if has_time { mtime } else { i64::MAX },
    }
}

fn is_package(name: &OsStr) -> bool {
    Path::new(name).extension().is_some_and(|extension| {
        [
            "app",
            "bundle",
            "framework",
            "photoslibrary",
            "photolibrary",
            "xcarchive",
            "xcodeproj",
            "xcworkspace",
            "rtfd",
            "appex",
            "plugin",
        ]
        .iter()
        .any(|value| extension.as_bytes().eq_ignore_ascii_case(value.as_bytes()))
    })
}

/// Immutable, arena-backed snapshot. Paths are materialized on demand.
#[derive(Default)]
pub struct ScanTree {
    nodes: Vec<Node>,
    inodes: Vec<u64>,
    pub(super) links: HashMap<Identity, LinkData>,
    directories: Vec<Directory>,
    names: Names,
    roots: Vec<NodeId>,
    root_paths: Vec<PathBuf>,
    root_devices: Vec<Option<libc::dev_t>>,
}

impl ScanTree {
    pub fn roots(&self) -> &[NodeId] {
        &self.roots
    }

    pub fn len(&self) -> usize {
        self.nodes.len()
    }

    pub fn is_empty(&self) -> bool {
        self.nodes.is_empty()
    }

    pub fn node_ids(&self) -> impl ExactSizeIterator<Item = NodeId> + '_ {
        0..self.nodes.len() as u32
    }

    pub fn child_ids(&self, id: NodeId) -> impl Iterator<Item = NodeId> + '_ {
        let first = self
            .nodes
            .get(id as usize)
            .and_then(|node| self.directory(node))
            .map(|directory| directory.child);
        std::iter::successors(first.filter(|&id| id != NO_NODE), |&id| {
            let next = self.nodes[id as usize].sibling;
            (next != NO_NODE).then_some(next)
        })
    }

    pub fn node_name(&self, id: NodeId) -> Option<&OsStr> {
        let node = self.nodes.get(id as usize)?;
        Some(self.name(node))
    }

    pub fn node_kind(&self, id: NodeId) -> Option<NodeKind> {
        self.nodes.get(id as usize).map(|node| node.kind)
    }

    pub fn node_status(&self, id: NodeId) -> Option<NodeStatus> {
        self.nodes.get(id as usize).map(|node| node.status)
    }

    pub fn node_is_dataless(&self, id: NodeId) -> bool {
        self.nodes
            .get(id as usize)
            .is_some_and(|node| node.flags & DATALESS != 0)
    }

    pub fn node_alloc_bytes(&self, id: NodeId) -> Option<u64> {
        self.nodes.get(id as usize).map(|node| node.alloc)
    }

    pub fn node(&self, id: NodeId) -> Option<NodeSummary> {
        let node = self.nodes.get(id as usize)?;
        let stats = self.stats(node);
        Some(NodeSummary {
            id,
            parent: (node.parent != NO_NODE).then_some(node.parent),
            name: self.name(node).to_string_lossy().into_owned(),
            kind: node.kind,
            status: node.status,
            alloc_bytes: node.alloc,
            apparent_bytes: node.apparent,
            file_count: stats.files,
            mtime: node.mtime,
            newest_mtime: if stats.newest == i64::MIN {
                node.mtime
            } else {
                stats.newest
            },
            oldest_mtime: if stats.oldest == i64::MAX {
                node.mtime
            } else {
                stats.oldest
            },
            is_linked: node.flags & LINKED != 0,
            is_dataless: node.flags & DATALESS != 0,
            is_package: node.flags & PACKAGE != 0,
        })
    }

    pub(super) fn node_parent(&self, id: NodeId) -> Option<NodeId> {
        let parent = self.nodes[id as usize].parent;
        (parent != NO_NODE).then_some(parent)
    }

    pub(super) fn owning_device(&self, mut id: NodeId) -> Option<libc::dev_t> {
        while let Some(parent) = self.node_parent(id) {
            id = parent;
        }
        let root = self.roots.binary_search(&id).ok()?;
        self.root_devices[root]
    }

    pub(super) fn own_entry(&self, id: NodeId, device: Option<libc::dev_t>) -> Entry {
        let node = &self.nodes[id as usize];
        let inode = self.inodes[id as usize];
        let identity = device
            .filter(|_| inode != 0)
            .map(|device| Identity { inode, device });
        let child_size = self.child_ids(id).fold((0_u64, 0_u64), |sizes, child| {
            let child = &self.nodes[child as usize];
            (
                sizes.0.saturating_add(child.alloc),
                sizes.1.saturating_add(child.apparent),
            )
        });
        Entry {
            identity,
            kind: node.kind,
            status: node.status,
            alloc_bytes: node.alloc.saturating_sub(child_size.0),
            apparent_bytes: node.apparent.saturating_sub(child_size.1),
            mtime: node.mtime,
            linked: node.flags & LINKED != 0,
            dataless: node.flags & DATALESS != 0,
        }
    }

    pub fn node_disk_path(&self, mut id: NodeId) -> Option<PathBuf> {
        let mut tail = Vec::new();
        let mut node = self.nodes.get(id as usize)?;
        while node.parent != NO_NODE {
            tail.push(self.name(node));
            id = node.parent;
            node = &self.nodes[id as usize];
        }
        let root = self.roots.binary_search(&id).ok()?;
        let mut path = self.root_paths[root].clone();
        path.extend(tail.into_iter().rev());
        Some(path)
    }

    pub fn node_path(&self, id: NodeId) -> Option<PathBuf> {
        let path = self.node_disk_path(id)?;
        Some(display_path(&path))
    }

    /// Follow an indexed display path as far as it still has browsable folders.
    pub fn directory_at_or_above(&self, path: &Path) -> Option<NodeId> {
        let browsable = |id| {
            self.node_kind(id) == Some(NodeKind::Directory)
                && self.node_status(id) == Some(NodeStatus::Complete)
                && !self.node_is_dataless(id)
        };
        let (mut id, remaining) = self
            .roots
            .iter()
            .copied()
            .filter(|&id| browsable(id))
            .filter_map(|id| Some((id, path.strip_prefix(self.node_path(id)?).ok()?)))
            .min_by_key(|(_, remaining)| remaining.components().count())?;

        for part in remaining.components() {
            let Some(child) = self
                .child_ids(id)
                .find(|&child| self.node_name(child) == Some(part.as_os_str()) && browsable(child))
            else {
                break;
            };
            id = child;
        }
        Some(id)
    }

    pub fn node_children(
        &self,
        id: NodeId,
        sort: NodeSort,
        limit: usize,
        offset: usize,
    ) -> Vec<NodeSummary> {
        if limit == 0 {
            return Vec::new();
        }
        let mut ids: Vec<_> = self.child_ids(id).collect();
        let end = offset.saturating_add(limit).min(ids.len());
        if offset >= end {
            return Vec::new();
        }
        let cmp = |&left: &NodeId, &right: &NodeId| self.compare(left, right, sort);
        if end < ids.len() {
            ids.select_nth_unstable_by(end, cmp);
        }
        ids[..end].sort_unstable_by(cmp);
        ids[offset..end]
            .iter()
            .filter_map(|&id| self.node(id))
            .collect()
    }

    pub fn search_names(&self, query: &str, limit: usize) -> Vec<NodeSummary> {
        self.matching_name_ids(query)
            .take(limit)
            .filter_map(|id| self.node(id))
            .collect()
    }

    /// Return a page in snapshot node order and the total count across the snapshot.
    pub fn search_names_page(
        &self,
        query: &str,
        limit: usize,
        offset: usize,
    ) -> (Vec<NodeSummary>, usize) {
        let mut nodes = Vec::new();
        let mut total_matches = 0;
        for (index, id) in self.matching_name_ids(query).enumerate() {
            total_matches = index + 1;
            if index >= offset && nodes.len() < limit {
                nodes.push(self.node(id).unwrap());
            }
        }
        (nodes, total_matches)
    }

    fn matching_name_ids(&self, query: &str) -> impl Iterator<Item = NodeId> + '_ {
        let query: String = query.to_lowercase().nfc().collect();
        self.node_ids().filter(move |&id| {
            let name = self.node_name(id).unwrap().to_string_lossy().to_lowercase();
            name.contains(&query)
                || (!name.is_ascii() && name.nfc().collect::<String>().contains(&query))
        })
    }

    fn directory(&self, node: &Node) -> Option<&Directory> {
        (node.kind == NodeKind::Directory)
            .then(|| &self.directories[node.name_or_directory as usize])
    }

    fn name(&self, node: &Node) -> &OsStr {
        self.names.get(
            self.directory(node)
                .map_or(node.name_or_directory, |directory| directory.name),
        )
    }

    fn stats(&self, node: &Node) -> Stats {
        self.directory(node).map_or_else(
            || leaf_stats(node.kind, node.status, node.mtime),
            |directory| directory.stats,
        )
    }

    fn compare(&self, left: NodeId, right: NodeId, sort: NodeSort) -> Ordering {
        let a = &self.nodes[left as usize];
        let b = &self.nodes[right as usize];
        let order = match sort {
            NodeSort::AllocatedDescending => b.alloc.cmp(&a.alloc),
            NodeSort::ApparentDescending => b.apparent.cmp(&a.apparent),
            NodeSort::NewestFirst => self.stats(b).newest.cmp(&self.stats(a).newest),
            NodeSort::NameAscending => Ordering::Equal,
        };
        order.then_with(|| self.name(a).cmp(self.name(b)))
    }
}

pub(super) fn display_path(path: &Path) -> PathBuf {
    match path.strip_prefix(DATA_VOLUME) {
        Ok(relative) => Path::new("/").join(relative),
        Err(_) => path.to_owned(),
    }
}
