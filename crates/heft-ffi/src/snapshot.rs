use std::cmp::Reverse;
use std::collections::{BinaryHeap, HashMap};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use heft_core::layout::{self, HeightMetric};
use heft_core::scan::{
    NodeKind, NodeSort, NodeStatus, NodeSummary as CoreNode, ScanOptions, ScanTree, rescan_start,
};

use crate::recommendations::Recommendations;
use crate::scan::{RustScanControl, wait_for_scan};
use crate::{
    BridgeError, LayoutBuffer, NameSearchPage, NodeSummary, PathExplanation, Recommendation,
    RuleSummary, ScanCoverage, ScanNodeStatus,
};

#[derive(uniffi::Object)]
pub struct RustSnapshot {
    tree: Arc<ScanTree>,
    coverage: ScanCoverage,
    recommendations: Recommendations,
}

#[uniffi::export]
impl RustSnapshot {
    pub fn roots(&self) -> Vec<NodeSummary> {
        self.tree
            .roots()
            .iter()
            .filter_map(|&id| self.tree.node(id))
            .map(|node| self.summary(node))
            .collect()
    }

    pub fn unreadable_count(&self) -> u64 {
        self.coverage.unreadable_privacy + self.coverage.io_errors
    }

    pub fn coverage(&self) -> ScanCoverage {
        self.coverage.clone()
    }

    pub fn rule_errors(&self) -> Vec<String> {
        self.recommendations.rule_errors()
    }

    pub fn rules(&self) -> Result<Vec<RuleSummary>, BridgeError> {
        Ok(self.recommendations.rules(&self.tree))
    }

    pub fn recommendations(&self) -> Result<Vec<Recommendation>, BridgeError> {
        Ok(self.recommendations.items(&self.tree))
    }

    /// Keep the index and discard any recommendation results from the old options.
    pub fn with_recommendation_options(
        &self,
        disabled_rules: Vec<String>,
        ignored_paths: Vec<String>,
        allow_generic_builds: bool,
    ) -> Arc<RustSnapshot> {
        self.with_recommendations(self.recommendations.with_options(
            disabled_rules,
            ignored_paths,
            Some(allow_generic_builds),
        ))
    }

    /// Prepare a new snapshot without publishing any results to this snapshot.
    pub fn check_recommendations(
        &self,
        control: Arc<RustScanControl>,
    ) -> Result<Arc<RustSnapshot>, BridgeError> {
        Ok(self.with_recommendations(self.recommendations.checked(&self.tree, &control)?))
    }

    pub fn revalidate(&self, id: u64, extra_confirmed: bool) -> Result<(), BridgeError> {
        self.recommendations.revalidate(id, extra_confirmed)
    }

    pub fn rescan(
        &self,
        paths: Vec<String>,
        control: Arc<RustScanControl>,
    ) -> Result<Arc<RustSnapshot>, BridgeError> {
        control.check()?;
        let paths = paths.into_iter().map(PathBuf::from).collect();
        let handle = rescan_start(self.tree.clone(), paths, ScanOptions::default())
            .map_err(BridgeError::failure)?;
        let tree = wait_for_scan(handle, &control, None)?;
        let snapshot = Self::new(tree, self.recommendations.refreshed());
        control.check()?;
        Ok(Arc::new(snapshot))
    }

    #[allow(clippy::too_many_arguments)]
    pub fn layout(
        &self,
        node_id: u32,
        width: f32,
        height: f32,
        max_boxes: u32,
        minimum_pixel_area: f32,
        height_metric: String,
        growth: HashMap<String, u64>,
    ) -> Result<LayoutBuffer, BridgeError> {
        let mut path = self
            .tree
            .node_path(node_id)
            .ok_or_else(|| missing_node(node_id))?;
        let metric = match height_metric.as_str() {
            "age" => None,
            "count" => Some(HeightMetric::FileCount),
            "growth" => Some(HeightMetric::Growth(&growth)),
            _ => return Err(BridgeError::failure("Unknown treemap height metric.")),
        };
        let mut boxes = layout::layout(
            &self.tree,
            node_id,
            width,
            height,
            max_boxes,
            minimum_pixel_area,
        );
        if let Some(metric) = metric {
            layout::apply_height_metric(&self.tree, &mut boxes, metric);
        }
        let colors = self.recommendations.colors();
        let mut buffer = LayoutBuffer {
            geometry: Vec::with_capacity(boxes.len() * 20),
            colors: Vec::with_capacity(boxes.len() * 4),
            node_ids: Vec::with_capacity(boxes.len() * 4),
        };
        for region in boxes {
            for value in [
                region.x,
                region.y,
                region.width,
                region.depth,
                region.height,
            ] {
                buffer.geometry.extend_from_slice(&value.to_le_bytes());
            }
            let mut color = region.category;
            if let Some((colors, name)) = colors.zip(self.tree.node_name(region.node_id)) {
                path.push(name);
                color = colors.get(&path).copied().unwrap_or(color);
                path.pop();
            }
            buffer.colors.extend_from_slice(&color.to_le_bytes());
            buffer
                .node_ids
                .extend_from_slice(&region.node_id.to_le_bytes());
        }
        Ok(buffer)
    }

    pub fn children(
        &self,
        node_id: u32,
        limit: u32,
        offset: u32,
    ) -> Result<Vec<NodeSummary>, BridgeError> {
        self.require_node(node_id)?;
        Ok(self
            .tree
            .node_children(
                node_id,
                NodeSort::AllocatedDescending,
                limit as usize,
                offset as usize,
            )
            .into_iter()
            .map(|node| self.summary(node))
            .collect())
    }

    pub fn node(&self, id: u32) -> Result<NodeSummary, BridgeError> {
        Ok(self.summary(self.require_node(id)?))
    }

    /// Return the scanned root and all parents through the requested node.
    pub fn lineage(&self, id: u32) -> Result<Vec<NodeSummary>, BridgeError> {
        Ok(self.node_lineage(self.require_node(id)?))
    }

    /// Restore a directory by display path, falling back to its nearest browsable ancestor.
    pub fn directory_lineage(&self, path: String) -> Vec<NodeSummary> {
        self.tree
            .directory_at_or_above(Path::new(&path))
            .and_then(|id| self.tree.node(id))
            .map_or_else(Vec::new, |node| self.node_lineage(node))
    }

    /// Read current rule evidence without assessing the whole scan or changing any files.
    pub fn explain_node(
        &self,
        id: u32,
        disabled_rules: Vec<String>,
        ignored_paths: Vec<String>,
    ) -> Result<PathExplanation, BridgeError> {
        let node = self.require_node(id)?;
        if node.status != NodeStatus::Complete || node.is_dataless {
            return Err(BridgeError::failure(
                "This item is unavailable for inspection.",
            ));
        }
        let path = self.tree.node_path(id).ok_or_else(|| missing_node(id))?;
        Ok(self
            .recommendations
            .with_options(disabled_rules, ignored_paths, None)
            .explain(&path))
    }

    pub fn search_names(&self, query: String, limit: u32) -> Result<Vec<NodeSummary>, BridgeError> {
        Ok(self
            .tree
            .search_names(&query, limit as usize)
            .into_iter()
            .map(|node| self.summary(node))
            .collect())
    }

    pub fn search_names_page(&self, query: String, limit: u32, offset: u32) -> NameSearchPage {
        let (nodes, total_matches) =
            self.tree
                .search_names_page(&query, limit as usize, offset as usize);
        NameSearchPage {
            nodes: nodes.into_iter().map(|node| self.summary(node)).collect(),
            total_matches: total_matches as u32,
        }
    }

    pub fn top_directories(&self, limit: u32) -> Result<Vec<NodeSummary>, BridgeError> {
        if limit == 0 {
            return Ok(Vec::new());
        }

        let mut largest = BinaryHeap::new();
        for id in self.tree.node_ids() {
            if self.tree.node_kind(id) != Some(NodeKind::Directory) {
                continue;
            }
            let entry = Reverse((self.tree.node_alloc_bytes(id).unwrap_or(0), Reverse(id)));
            if largest.len() < limit as usize {
                largest.push(entry);
            } else if largest.peek().is_some_and(|smallest| entry < *smallest) {
                largest.pop();
                largest.push(entry);
            }
        }

        Ok(largest
            .into_sorted_vec()
            .into_iter()
            .filter_map(|Reverse((_, Reverse(id)))| self.tree.node(id))
            .map(|node| self.summary(node))
            .collect())
    }
}

impl RustSnapshot {
    pub(crate) fn new(tree: ScanTree, recommendations: Recommendations) -> Self {
        let mut coverage = ScanCoverage::default();
        for id in tree.node_ids() {
            match tree.node_status(id) {
                Some(NodeStatus::UnreadablePrivacy) => coverage.unreadable_privacy += 1,
                Some(NodeStatus::IoError) => coverage.io_errors += 1,
                Some(NodeStatus::MountSkipped) => coverage.mounts_skipped += 1,
                _ => {}
            }
            coverage.dataless += u64::from(tree.node_is_dataless(id));
        }
        Self {
            tree: Arc::new(tree),
            coverage,
            recommendations,
        }
    }

    fn with_recommendations(&self, recommendations: Recommendations) -> Arc<Self> {
        Arc::new(Self {
            tree: self.tree.clone(),
            coverage: self.coverage.clone(),
            recommendations,
        })
    }

    fn require_node(&self, id: u32) -> Result<CoreNode, BridgeError> {
        self.tree.node(id).ok_or_else(|| missing_node(id))
    }

    fn node_lineage(&self, node: CoreNode) -> Vec<NodeSummary> {
        let mut lineage = Vec::new();
        let mut current = Some(node);
        while let Some(node) = current {
            current = node.parent.and_then(|parent| self.tree.node(parent));
            lineage.push(self.summary(node));
        }
        lineage.reverse();
        lineage
    }

    fn summary(&self, node: CoreNode) -> NodeSummary {
        let path = self
            .tree
            .node_path(node.id)
            .expect("a scan node has a path");
        NodeSummary {
            id: node.id,
            name: node.name,
            path: path.to_string_lossy().into_owned(),
            allocated_bytes: node.alloc_bytes,
            file_count: node.file_count,
            is_directory: node.kind == NodeKind::Directory,
            status: match node.status {
                NodeStatus::Complete => ScanNodeStatus::Complete,
                NodeStatus::UnreadablePrivacy => ScanNodeStatus::UnreadablePrivacy,
                NodeStatus::IoError => ScanNodeStatus::IoError,
                NodeStatus::MountSkipped => ScanNodeStatus::MountSkipped,
                NodeStatus::DuplicateDirectory => ScanNodeStatus::DuplicateDirectory,
            },
            is_unreadable: node.status.is_error(),
            is_dataless: node.is_dataless,
        }
    }
}

fn missing_node(id: u32) -> BridgeError {
    BridgeError::failure(format_args!("Node {id} is not in this scan."))
}
