//! Area-proportional, squarified layouts for one directory at a time.
use crate::scan::{NodeId, ScanTree};
use std::{cmp::Reverse, collections::BinaryHeap, time::SystemTime};

#[derive(Clone, Copy, Debug)]
pub struct LayoutBox {
    pub x: f32,
    pub y: f32,
    pub width: f32,
    pub depth: f32,
    pub height: f32,
    pub category: u32,
    pub node_id: NodeId,
}

const OTHER: NodeId = u32::MAX;
const MAX_BOXES: usize = 20_000;

pub fn layout(
    tree: &ScanTree,
    node_id: NodeId,
    width: f32,
    height: f32,
    max_boxes: u32,
    minimum_pixel_area: f32,
) -> Vec<LayoutBox> {
    if !(width > 0. && height > 0. && width.is_finite() && height.is_finite())
        || !minimum_pixel_area.is_finite()
        || max_boxes == 0
    {
        return Vec::new();
    }
    let limit = (max_boxes as usize).min(MAX_BOXES);
    let mut largest = BinaryHeap::new();
    let mut total = 0u128;
    for id in tree.child_ids(node_id) {
        let bytes = tree.node_alloc_bytes(id).unwrap_or(0);
        if bytes == 0 {
            continue;
        }
        total += u128::from(bytes);
        let item = Reverse((bytes, Reverse(id)));
        if largest.len() < limit {
            largest.push(item);
        } else if let Some(mut smallest) = largest.peek_mut() {
            if item < *smallest {
                *smallest = item;
            }
        }
    }
    if total == 0 {
        return Vec::new();
    }
    let width = f64::from(width);
    let height = f64::from(height);
    let area_per_byte = width * height / total as f64;
    let mut items = Vec::new();
    let mut remainder = total;
    for Reverse((bytes, Reverse(id))) in largest.into_sorted_vec() {
        if bytes as f64 * area_per_byte < f64::from(minimum_pixel_area) {
            break;
        }
        items.push((id, u128::from(bytes)));
        remainder -= u128::from(bytes);
    }
    if remainder != 0 {
        if items.len() == limit {
            remainder += items.pop().unwrap().1;
        }
        items.push((OTHER, remainder));
        items.sort_by_key(|&(id, bytes)| (Reverse(bytes), id));
    }
    let now = SystemTime::now()
        .duration_since(SystemTime::UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs() as i64;
    let focus_path = tree.node_path(node_id);
    let system = [
        "/System",
        "/Applications",
        "/Library",
        "/usr",
        "/opt",
        "/bin",
        "/sbin",
    ]
    .iter()
    .any(|p| focus_path.as_ref().is_some_and(|path| path.starts_with(p)));
    let mut boxes = squarify(&items, width, height, total);
    for b in &mut boxes {
        if let Some(node) = tree.node(b.node_id) {
            b.category = if node.status.is_error() {
                5
            } else if node.is_dataless {
                4
            } else if system {
                3
            } else {
                2
            };
            let days = now.saturating_sub(node.newest_mtime).max(0) as f64 / 86400.;
            b.height = (days.ln_1p() / 366_f64.ln()).min(1.) as f32;
        }
    }
    boxes
}

/// Alternate height encodings. `layout` already supplies age as its default.
pub enum HeightMetric<'a> {
    FileCount,
    /// Positive changes in allocated bytes, keyed by the normalized display path
    /// recorded in history. An unsampled node stays flat.
    Growth(&'a std::collections::HashMap<String, u64>),
}

pub fn apply_height_metric(tree: &ScanTree, boxes: &mut [LayoutBox], metric: HeightMetric<'_>) {
    let mut maximum = 0_f32;
    for item in boxes.iter_mut() {
        let value = match metric {
            HeightMetric::FileCount => tree.node(item.node_id).map(|node| node.file_count),
            HeightMetric::Growth(samples) => tree
                .node_path(item.node_id)
                .and_then(|path| samples.get(path.to_str()?).copied()),
        }
        .unwrap_or_default();
        item.height = (value as f64).ln_1p() as f32;
        maximum = maximum.max(item.height);
    }
    if maximum > 0. {
        for item in boxes {
            item.height /= maximum;
        }
    }
}

fn squarify(items: &[(NodeId, u128)], width: f64, height: f64, total: u128) -> Vec<LayoutBox> {
    let mut result = Vec::with_capacity(items.len());
    let mut x = 0.;
    let mut y = 0.;
    let mut w = width;
    let mut h = height;
    let mut remaining = total;
    let mut start = 0;
    while start < items.len() && w > 0. && h > 0. {
        let side = w.min(h);
        let area_per_unit = w * h / remaining as f64;
        let aspect = |sum: u128, min: u128| {
            let area = sum as f64 * area_per_unit;
            let row_depth = area / side;
            (items[start].1 as f64 * area_per_unit / row_depth.powi(2))
                .max(row_depth.powi(2) / (min as f64 * area_per_unit))
        };
        let mut end = start + 1;
        let mut sum = items[start].1;
        let mut worst = aspect(sum, sum);
        while end < items.len() {
            let next = items[end].1;
            let next_worst = aspect(sum + next, next);
            if next_worst > worst {
                break;
            }
            end += 1;
            sum += next;
            worst = next_worst;
        }
        let vertical = w >= h;
        let thickness = if vertical { w } else { h } * (sum as f64 / remaining as f64);
        let mut offset = 0.;
        for &(id, bytes) in &items[start..end] {
            let length = side * bytes as f64 / sum as f64;
            let (bx, by, bw, bh) = if vertical {
                (x, y + offset, thickness, length)
            } else {
                (x + offset, y, length, thickness)
            };
            result.push(LayoutBox {
                x: (bx / width) as f32,
                y: (by / height) as f32,
                width: (bw / width) as f32,
                depth: (bh / height) as f32,
                height: 0.,
                category: 6,
                node_id: id,
            });
            offset += length;
        }
        if vertical {
            w -= thickness;
            x += thickness;
        } else {
            h -= thickness;
            y += thickness;
        }
        remaining -= sum;
        start = end;
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn budget_keeps_largest_and_preserves_the_rest_as_other() {
        let root = tempfile::tempdir().unwrap();
        for (name, blocks) in [("a", 1), ("b", 2), ("c", 8)] {
            std::fs::write(root.path().join(name), vec![55; 4096 * blocks]).unwrap();
        }
        let tree = crate::scan::scan(&[root.path().to_owned()], Default::default()).unwrap();
        let id = tree.roots()[0];
        let all = layout(&tree, id, 100., 100., 3, 0.);
        assert_eq!(all.len(), 3);
        let limited = layout(&tree, id, 100., 100., 2, 0.);
        assert_eq!(limited.len(), 2);
        assert_eq!(tree.node(limited[0].node_id).unwrap().name, "c");
        assert_eq!(limited[1].node_id, OTHER);
        let mut counted = limited.clone();
        apply_height_metric(&tree, &mut counted, HeightMetric::FileCount);
        assert_eq!(counted[0].height, 1.);
        assert_eq!(counted[1].height, 0.);
        let growth = [(
            tree.node_path(counted[0].node_id)
                .unwrap()
                .display()
                .to_string(),
            100,
        )]
        .into();
        apply_height_metric(&tree, &mut counted, HeightMetric::Growth(&growth));
        assert_eq!(counted[0].height, 1.);
        assert_eq!(counted[1].height, 0.);
        let tiny = layout(&tree, id, 1., 1., 100, 1.);
        assert_eq!(tiny.len(), 1);
        assert_eq!(tiny[0].node_id, OTHER);
        assert_eq!(tiny[0].width * tiny[0].depth, 1.);
    }

    #[test]
    fn area_matches_weight_without_overlap_on_portrait_and_landscape() {
        let items = [(0, 1000), (1, 90), (2, 60), (3, 30), (4, 10), (OTHER, 7)];
        for (w, h) in [(600., 400.), (300., 900.), (1., 1.)] {
            let boxes = squarify(&items, w, h, 1197);
            assert_eq!(boxes.len(), items.len());
            for (i, b) in boxes.iter().enumerate() {
                assert!((b.width * b.depth - items[i].1 as f32 / 1197.).abs() < 1e-6);
                assert!(
                    b.x >= 0.
                        && b.y >= 0.
                        && b.x + b.width <= 1.000001
                        && b.y + b.depth <= 1.000001
                );
                for a in &boxes[..i] {
                    assert!(
                        a.x + a.width <= b.x + 1e-6
                            || b.x + b.width <= a.x + 1e-6
                            || a.y + a.depth <= b.y + 1e-6
                            || b.y + b.depth <= a.y + 1e-6
                    );
                }
            }
        }
    }
}
