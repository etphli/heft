use heft_core::layout::layout;
use heft_core::scan::{ScanOptions, scan};
use std::{fs, time::Instant};

#[test]
#[ignore = "creates 20,000 allocated files on a temporary volume"]
fn time_first_layout_of_twenty_thousand_real_files() {
    let directory = tempfile::tempdir().unwrap();
    for i in 0..20_000 {
        fs::write(directory.path().join(i.to_string()), b"x").unwrap();
    }
    let tree = scan(&[directory.path().to_owned()], ScanOptions::default()).unwrap();
    let start = Instant::now();
    let boxes = layout(&tree, tree.roots()[0], 1920., 1080., 20_000, 0.);
    let elapsed = start.elapsed();
    assert_eq!(boxes.len(), 20_000);
    assert!(
        (boxes
            .iter()
            .map(|b| f64::from(b.width) * f64::from(b.depth))
            .sum::<f64>()
            - 1.)
            .abs()
            < 1e-5
    );
    println!("First layout of {} files: {elapsed:?}", boxes.len());
}
