pub mod archive;
pub mod collate;
pub mod ffi;
pub mod index;
pub mod list;
pub mod ops;
pub mod rename;
pub mod rules;
pub mod trash;

#[cfg(test)]
fn testdir(name: &str) -> std::path::PathBuf {
    let dir = std::env::temp_dir().join(format!("rfengine-{}-{name}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir.canonicalize().unwrap()
}
