use std::cmp::Reverse;
use std::collections::{BinaryHeap, HashMap};
use std::path::PathBuf;
use std::sync::Arc;

use heft_core::layout::{self, HeightMetric};
use heft_core::scan::{
    NodeKind, NodeSort, NodeSummary as CoreNode, ScanOptions, ScanTree, rescan_start,
};

use crate::recommendations::Recommendations;
use crate::scan::{RustScanControl, wait_for_scan};
use crate::{BridgeError, LayoutBuffer, NodeSummary, Recommendation, RuleSummary};

#[derive(uniffi::Object)]
pub struct RustSnapshot {
    tree: Arc<ScanTree>,
    unreadable_count: u64,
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
        self.unreadable_count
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

    pub fn search_names(&self, query: String, limit: u32) -> Result<Vec<NodeSummary>, BridgeError> {
        Ok(self
            .tree
            .search_names(&query, limit as usize)
            .into_iter()
            .map(|node| self.summary(node))
            .collect())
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
        let unreadable_count = tree
            .node_ids()
            .filter(|&id| tree.node_status(id).is_some_and(|status| status.is_error()))
            .count() as u64;
        Self {
            tree: Arc::new(tree),
            unreadable_count,
            recommendations,
        }
    }

    fn require_node(&self, id: u32) -> Result<CoreNode, BridgeError> {
        self.tree.node(id).ok_or_else(|| missing_node(id))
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
            is_unreadable: node.status.is_error(),
            is_dataless: node.is_dataless,
        }
    }
}

fn missing_node(id: u32) -> BridgeError {
    BridgeError::failure(format_args!("Node {id} is not in this scan."))
}
