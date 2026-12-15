//! Bulk rename: the three modes of Finder's "Rename Items" sheet.

use crate::list::cpath;
use serde::Deserialize;
use std::collections::HashSet;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};

#[derive(Deserialize)]
#[serde(rename_all = "lowercase", tag = "mode")]
pub enum Mode {
    Replace { find: String, with: String },
    Add { text: String, before: bool },
    /// "Name 1", "Name 2", …
    Format { name: String, start: u64, digits: usize, before: bool },
}

/// New names in the order given. The extension is never changed.
pub fn plan(names: &[String], mode: &Mode) -> Vec<String> {
    let rename = |(i, name): (usize, &String)| {
        let (stem, ext) = match name.rfind('.') {
            Some(i) if i > 0 => name.split_at(i),
            _ => (name.as_str(), ""),
        };
        let stem = match mode {
            Mode::Replace { find, .. } if find.is_empty() => stem.to_string(),
            Mode::Replace { find, with } => stem.replace(find.as_str(), with),
            Mode::Add { text, before: true } => format!("{text}{stem}"),
            Mode::Add { text, before: false } => format!("{stem}{text}"),
            Mode::Format { name, start, digits, before } => {
                let n = start + i as u64;
                if *before { format!("{n:0digits$}{name}") } else { format!("{name}{n:0digits$}") }
            }
        };
        format!("{stem}{ext}")
    };
    names.iter().enumerate().map(rename).collect()
}

/// Why the plan cannot run, or None.
pub fn problem(pairs: &[(PathBuf, PathBuf)]) -> Option<String> {
    let sources: HashSet<String> = pairs.iter().map(|(s, _)| fold(s)).collect();
    let mut targets = HashSet::new();
    for (_, dst) in pairs {
        let name = dst.file_name().unwrap_or_default().to_string_lossy();
        if name.is_empty() || name.starts_with('.') || name.contains(':') || name.len() > 255 {
            return Some(format!("“{name}” is not a valid name."));
        }
        if !targets.insert(fold(dst)) {
            return Some(format!("More than one item would be named “{name}”."));
        }
        if !sources.contains(&fold(dst)) && fs::symlink_metadata(dst).is_ok() {
            return Some(format!("“{name}” already exists."));
        }
    }
    None
}

/// APFS is case-insensitive by default, so "A" and "a" collide.
fn fold(p: &Path) -> String {
    p.to_string_lossy().to_lowercase()
}

/// Renames through temporary names, so swaps and shifts ("1"→"2", "2"→"3") work.
/// On failure everything already renamed goes back.
pub fn apply(pairs: &[(PathBuf, PathBuf)]) -> io::Result<()> {
    if let Some(why) = problem(pairs) {
        return Err(io::Error::other(why));
    }
    let temp = |i: usize, p: &Path| p.with_file_name(format!(".rfinder-rename-{}-{i}", std::process::id()));
    let mut steps: Vec<(PathBuf, PathBuf)> = Vec::new();
    let moving = || pairs.iter().enumerate().filter(|(_, (s, d))| s != d);
    steps.extend(moving().map(|(i, (s, _))| (s.clone(), temp(i, s))));
    steps.extend(moving().map(|(i, (s, d))| (temp(i, s), d.clone())));
    for (n, (from, to)) in steps.iter().enumerate() {
        if let Err(e) = rename_new(from, to) {
            for (from, to) in steps[..n].iter().rev() {
                let _ = rename_new(to, from);
            }
            return Err(e);
        }
    }
    Ok(())
}

fn rename_new(from: &Path, to: &Path) -> io::Result<()> {
    let (f, t) = (cpath(from)?, cpath(to)?);
    match unsafe { libc::renamex_np(f.as_ptr(), t.as_ptr(), libc::RENAME_EXCL) } {
        0 => Ok(()),
        _ => Err(io::Error::last_os_error()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn plans_and_shifts_names() {
        let names: Vec<String> = ["1.txt", "2.txt", "3"].map(String::from).to_vec();
        let go = |json: &str| plan(&names, &serde_json::from_str(json).unwrap());
        assert_eq!(go(r#"{"mode":"replace","find":"txt","with":"x"}"#), names);
        assert_eq!(go(r#"{"mode":"add","text":"a ","before":true}"#), ["a 1.txt", "a 2.txt", "a 3"]);
        let format = r#"{"mode":"format","name":"P","start":9,"digits":2,"before":false}"#;
        assert_eq!(go(format), ["P09.txt", "P10.txt", "P11"]);

        let dir = crate::testdir("rename");
        for n in ["1", "2", "3", "other"] {
            fs::write(dir.join(n), n).unwrap();
        }
        let pairs = |p: &[(&str, &str)]| p.iter().map(|(a, b)| (dir.join(a), dir.join(b))).collect::<Vec<_>>();
        apply(&pairs(&[("1", "2"), ("2", "3"), ("3", "Three")])).unwrap();
        assert_eq!(fs::read_to_string(dir.join("3")).unwrap(), "2");
        assert_eq!(fs::read_to_string(dir.join("Three")).unwrap(), "3");
        assert!(apply(&pairs(&[("2", "other")])).is_err());
        assert!(apply(&pairs(&[("2", "x"), ("3", "X")])).is_err());
        assert!(apply(&pairs(&[("2", "x"), ("missing", "y")])).is_err());
        assert_eq!(fs::read_to_string(dir.join("2")).unwrap(), "1");
        apply(&pairs(&[("other", "Other")])).unwrap();
    }
}
