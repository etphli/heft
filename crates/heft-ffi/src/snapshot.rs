use std::cmp::Reverse;
use std::collections::BinaryHeap;

use heft_core::layout;
use heft_core::scan::{NodeKind, NodeSort, NodeSummary as CoreNode, ScanTree};

use crate::{BridgeError, LayoutBuffer, NodeSummary, Recommendation, RuleSummary};

#[derive(uniffi::Object)]
pub struct RustSnapshot {
    pub(crate) tree: ScanTree,
    pub(crate) unreadable_count: u64,
    pub(crate) disabled_rules: Vec<String>,
    pub(crate) ignored_paths: Vec<String>,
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
        vec![format!(
            "The recommendation engine is unavailable. {} rules disabled, {} paths ignored.",
            self.disabled_rules.len(),
            self.ignored_paths.len()
        )]
    }

    pub fn rules(&self) -> Result<Vec<RuleSummary>, BridgeError> {
        Err(BridgeError::failure("Rules are unavailable."))
    }

    pub fn recommendations(&self) -> Result<Vec<Recommendation>, BridgeError> {
        Err(BridgeError::failure("Recommendations are unavailable."))
    }

    pub fn revalidate(&self, id: u64, extra_confirmed: bool) -> Result<(), BridgeError> {
        Err(BridgeError::failure(
            "Cleanup safety checks are unavailable.",
        ))
    }

    pub fn layout(
        &self,
        node_id: u32,
        width: f32,
        height: f32,
        max_boxes: u32,
        minimum_pixel_area: f32,
    ) -> Result<LayoutBuffer, BridgeError> {
        self.require_node(node_id)?;
        let boxes = layout::layout(
            &self.tree,
            node_id,
            width,
            height,
            max_boxes,
            minimum_pixel_area,
        );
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
            buffer
                .colors
                .extend_from_slice(&region.category.to_le_bytes());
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
    fn require_node(&self, id: u32) -> Result<CoreNode, BridgeError> {
        self.tree
            .node(id)
            .ok_or_else(|| BridgeError::failure(format_args!("Node {id} is not in this scan.")))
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
