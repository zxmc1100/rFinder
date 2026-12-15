//! Downloads rules: decides what would move where. The move itself is an ordinary,
//! undoable job, so planning doubles as the dry run.

use crate::collate::fold;
use crate::list::{DATALESS, FILE, HIDDEN, scan};
use crate::ops::unique;
use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use std::ffi::OsStr;
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};

/// Unfinished browser downloads.
const PARTIAL: [&str; 4] = ["download", "crdownload", "part", "partial"];

#[derive(Deserialize)]
pub struct Rule {
    pub name: String,
    pub enabled: bool,
    /// Any of these extensions; empty matches every file.
    pub extensions: Vec<String>,
    /// Text the name must contain; empty matches every file.
    pub contains: String,
    /// Only files untouched for this many days.
    pub older_than_days: i64,
    pub destination: PathBuf,
}

#[derive(Serialize)]
pub struct Planned {
    pub source: PathBuf,
    pub destination: PathBuf,
    pub rule: String,
}

impl Rule {
    fn matches(&self, name: &str, age: i64) -> bool {
        let ext = Path::new(name).extension().map(|e| fold(&e.to_string_lossy())).unwrap_or_default();
        self.enabled
            // A rule with no condition would sweep up everything.
            && !(self.extensions.is_empty() && self.contains.is_empty() && self.older_than_days <= 0)
            && (self.extensions.is_empty()
                || self.extensions.iter().any(|e| fold(e.trim().trim_start_matches('.')) == ext && !ext.is_empty()))
            && fold(name).contains(&fold(&self.contains))
            && age >= self.older_than_days * 86_400
    }
}

/// First matching rule wins. Files changed in the last `settle` seconds may still be downloading.
pub fn plan(folder: &Path, rules: &[Rule], now: i64, settle: i64) -> std::io::Result<Vec<Planned>> {
    let mut out: Vec<Planned> = Vec::new();
    let mut taken = HashSet::new();
    let mut files = Vec::new();
    scan(folder, |raw| {
        if raw.kind == FILE && raw.flags & (HIDDEN | DATALESS) == 0 {
            files.push((OsStr::from_bytes(raw.name).to_owned(), now - raw.mtime, now - raw.added.max(raw.mtime)));
        }
    })?;
    files.sort();
    for (name, age, idle) in files {
        let text = name.to_string_lossy();
        let partial = Path::new(&name).extension().and_then(OsStr::to_str).is_some_and(|e| PARTIAL.contains(&e));
        if partial || idle < settle {
            continue;
        }
        let Some(rule) = rules.iter().find(|r| r.matches(&text, age)) else { continue };
        if !rule.destination.is_absolute() || rule.destination == folder {
            continue;
        }
        let mut dst = unique(&rule.destination.join(&name));
        while !taken.insert(dst.clone()) {
            let stem = dst.file_stem().unwrap_or_default().to_string_lossy().into_owned();
            let ext = dst.extension().map(|e| format!(".{}", e.to_string_lossy())).unwrap_or_default();
            dst = unique(&dst.with_file_name(format!("{stem} 2{ext}")));
        }
        out.push(Planned { source: folder.join(&name), destination: dst, rule: rule.name.clone() });
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn plans_without_touching_anything() {
        let dir = crate::testdir("rules");
        for f in ["a.JPG", "b.png", "invoice march.pdf", "c.pdf", "d.jpg.crdownload", ".e.jpg", "README"] {
            std::fs::write(dir.join(f), "").unwrap();
        }
        std::fs::create_dir_all(dir.join("Pics")).unwrap();
        std::fs::write(dir.join("Pics/b.png"), "").unwrap();
        let rule = |exts: &[&str], contains: &str, days, dest: &str| Rule {
            name: dest.into(),
            enabled: true,
            extensions: exts.iter().map(|s| s.to_string()).collect(),
            contains: contains.into(),
            older_than_days: days,
            destination: dir.join(dest),
        };
        let rules = [
            rule(&["jpg", ".png"], "", 0, "Pics"),
            rule(&["pdf"], "Invoice", 0, "Bills"),
            rule(&["pdf"], "", 30, "Old"),
            rule(&[], "", 0, "Everything"),
        ];
        let now = std::time::UNIX_EPOCH.elapsed().unwrap().as_secs() as i64;
        let plan_at = |now, settle| -> Vec<(String, String)> {
            let show = |p: &Path| p.strip_prefix(&dir).unwrap().to_string_lossy().into_owned();
            plan(&dir, &rules, now, settle).unwrap().iter().map(|p| (show(&p.source), show(&p.destination))).collect()
        };
        let expected = [("a.JPG", "Pics/a.JPG"), ("b.png", "Pics/b 2.png"), ("invoice march.pdf", "Bills/invoice march.pdf")];
        assert_eq!(plan_at(now, 0), expected.map(|(a, b)| (a.to_string(), b.to_string())));
        assert!(plan_at(now, 60).is_empty());
        assert_eq!(plan_at(now + 40 * 86_400, 0).len(), 4);
        assert!(dir.join("a.JPG").exists() && !dir.join("Bills").exists());
    }
}
