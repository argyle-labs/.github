// Fills the dir `target` links to, whose name carries workflow commands on new
// lines, so the harness reports where the bin resolves.
fn main() {
    let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join(std::fs::read_link("target").unwrap()).join("release");
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join("hostile-link"), "x").unwrap();
}
