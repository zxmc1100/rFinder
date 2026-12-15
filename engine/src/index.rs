//! In-memory filename index: instant search, kept fresh by FSEvents.

use crate::collate::fold;
use crate::list::{BACKGROUND, DATALESS, DIR, HIDDEN, scan};
use rayon::prelude::*;
use std::collections::HashMap;
use std::ffi::OsStr;
use std::fs::{self, File};
use std::io::{self, BufWriter, Write};
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::sync::{LazyLock, Mutex, RwLock};

/// Folders that Finder shows as one file. Searching inside them only adds noise.
const PACKAGES: [&str; 16] = [
    "app", "bundle", "framework", "plugin", "kext", "xcodeproj", "xcworkspace", "playground", "photoslibrary",
    "musiclibrary", "tvlibrary", "imovielibrary", "fcpbundle", "logicx", "band", "rtfd",
];

const IS_FILE: u8 = 0;
const IS_DIR: u8 = 1;

/// One folder's visible names, each preceded by IS_FILE or IS_DIR. Neither byte can occur
/// in a real name in practice, so the blob splits back into names without an offset table.
struct Names {
    blob: Box<[u8]>,
    ascii: bool,
}

impl Names {
    fn iter(&self) -> impl Iterator<Item = (bool, &[u8])> {
        let mut rest = &self.blob[..];
        std::iter::from_fn(move || {
            let (&kind, tail) = rest.split_first()?;
            let end = tail.iter().position(|&b| b <= IS_DIR).unwrap_or(tail.len());
            rest = &tail[end..];
            Some((kind == IS_DIR, &tail[..end]))
        })
    }
}

#[derive(Default)]
struct Index {
    dirs: HashMap<Box<str>, Names>,
    roots: Vec<PathBuf>,
    /// Never indexed, however they are reached.
    skip: Vec<PathBuf>,
}

static INDEX: LazyLock<RwLock<Index>> = LazyLock::new(RwLock::default);

fn read_dir(dir: &Path, skip: &[PathBuf]) -> Option<(Names, Vec<PathBuf>)> {
    let mut blob = Vec::new();
    let mut subdirs = Vec::new();
    scan(dir, |raw| {
        if raw.flags & HIDDEN != 0 || raw.name.iter().any(|&b| b <= IS_DIR) {
            return;
        }
        blob.push(if raw.kind == DIR { IS_DIR } else { IS_FILE });
        blob.extend_from_slice(raw.name);
        // Listing a cloud-only folder would download it.
        if raw.kind == DIR && raw.flags & DATALESS == 0 {
            let path = dir.join(OsStr::from_bytes(raw.name));
            let package = path.extension().and_then(OsStr::to_str).is_some_and(|e| PACKAGES.contains(&e));
            if !package && !skip.contains(&path) {
                subdirs.push(path);
            }
        }
    })
    .ok()?;
    let ascii = blob.is_ascii();
    Some((Names { blob: blob.into(), ascii }, subdirs))
}

fn walk(root: PathBuf, skip: &[PathBuf]) -> HashMap<Box<str>, Names> {
    let found = Mutex::new(HashMap::new());
    fn visit<'s>(s: &rayon::Scope<'s>, dir: PathBuf, skip: &'s [PathBuf], found: &'s Mutex<HashMap<Box<str>, Names>>) {
        let Some((names, subdirs)) = read_dir(&dir, skip) else { return };
        for d in subdirs {
            s.spawn(move |s| visit(s, d, skip, found));
        }
        found.lock().unwrap_or_else(|e| e.into_inner()).insert(dir.to_string_lossy().into(), names);
    }
    BACKGROUND.scope(|s| visit(s, root, skip, &found));
    found.into_inner().unwrap_or_else(|e| e.into_inner())
}

/// Blocks until every root has been walked; returns the number of names.
pub fn build(roots: Vec<PathBuf>, skip: Vec<PathBuf>) -> usize {
    let mut dirs = HashMap::new();
    for r in &roots {
        dirs.extend(walk(r.clone(), &skip));
    }
    let count = dirs.values().map(|n| n.iter().count()).sum();
    *INDEX.write().unwrap_or_else(|e| e.into_inner()) = Index { dirs, roots, skip };
    count
}

const MAGIC: &[u8] = b"rfindex1";

/// Writes the index so the next launch can search before its own walk is done.
pub fn save(file: &Path) -> io::Result<()> {
    let partial = file.with_extension("partial");
    let mut out = BufWriter::new(File::create(&partial)?);
    out.write_all(MAGIC)?;
    for (dir, names) in &INDEX.read().unwrap_or_else(|e| e.into_inner()).dirs {
        for part in [dir.as_bytes(), &names.blob] {
            out.write_all(&(part.len() as u32).to_le_bytes())?;
            out.write_all(part)?;
        }
    }
    out.into_inner()?.sync_all()?;
    fs::rename(partial, file)
}

/// Loads a saved index. It may be out of date, so `build` should still follow.
pub fn load(file: &Path) -> io::Result<()> {
    let data = fs::read(file)?;
    let mut rest = data.strip_prefix(MAGIC).ok_or(io::ErrorKind::InvalidData)?;
    let mut part = || -> Option<&[u8]> {
        let (len, tail) = rest.split_first_chunk::<4>()?;
        let (part, tail) = tail.split_at_checked(u32::from_le_bytes(*len) as usize)?;
        rest = tail;
        Some(part)
    };
    let mut dirs = HashMap::new();
    while let (Some(dir), Some(blob)) = (part(), part()) {
        dirs.insert(String::from_utf8_lossy(dir).into(), Names { blob: blob.into(), ascii: blob.is_ascii() });
    }
    INDEX.write().unwrap_or_else(|e| e.into_inner()).dirs = dirs;
    Ok(())
}

/// Re-reads one folder after FSEvents reported a change in it.
pub fn touch(dir: &Path) {
    let key = dir.to_string_lossy();
    let (known, skip) = {
        let index = INDEX.read().unwrap_or_else(|e| e.into_inner());
        let parent_known = dir.parent().is_some_and(|p| index.dirs.contains_key(p.to_string_lossy().as_ref()));
        if !index.dirs.contains_key(key.as_ref()) && !(parent_known && listed(&index, dir)) {
            // Hidden, skipped or outside the roots. A new folder arrives through its parent.
            return;
        }
        let children: Vec<PathBuf> = index.dirs.get(key.as_ref()).map_or(Vec::new(), |n| {
            n.iter().filter(|(is_dir, _)| *is_dir).map(|(_, n)| dir.join(OsStr::from_bytes(n))).collect()
        });
        (children, index.skip.clone())
    };
    let fresh = read_dir(dir, &skip);
    let mut added = HashMap::new();
    let mut gone = known;
    if let Some((_, subdirs)) = &fresh {
        for d in subdirs.iter().filter(|d| !gone.contains(d)) {
            added.extend(walk(d.clone(), &skip));
        }
        gone.retain(|d| !subdirs.contains(d));
    }
    let mut index = INDEX.write().unwrap_or_else(|e| e.into_inner());
    match fresh {
        Some((names, _)) => drop(index.dirs.insert(key.into(), names)),
        None => gone = vec![dir.to_path_buf()],
    }
    if !gone.is_empty() {
        index.dirs.retain(|p, _| !gone.iter().any(|g| Path::new(&**p).starts_with(g)));
    }
    index.dirs.extend(added);
}

fn listed(index: &Index, dir: &Path) -> bool {
    index.roots.iter().any(|r| r == dir)
        || dir.parent().and_then(|p| index.dirs.get(p.to_string_lossy().as_ref())).is_some_and(|n| {
            let name = dir.file_name().unwrap_or_default().as_bytes();
            !index.skip.iter().any(|s| s == dir) && n.iter().any(|(is_dir, n)| is_dir && n == name)
        })
}

fn contains(name: &[u8], needle: &[u8]) -> Option<usize> {
    let (first, rest) = needle.split_first()?;
    let last = name.len().checked_sub(needle.len())?;
    (0..=last).find(|&i| {
        name[i].to_ascii_lowercase() == *first && name[i + 1..i + needle.len()].eq_ignore_ascii_case(rest)
    })
}

/// Paths whose name contains every word of `query`, best match first.
pub fn search(query: &str, scope: &Path, limit: usize) -> Vec<String> {
    let folded = fold(query);
    let words: Vec<&[u8]> = folded.split_whitespace().map(str::as_bytes).collect();
    let Some(&first) = words.first() else { return Vec::new() };
    let index = INDEX.read().unwrap_or_else(|e| e.into_inner());
    let whole = scope == Path::new("/");
    // Other disks, hidden folders and ~/Library are not indexed, so they are walked on the spot.
    let live = (!whole && !index.dirs.contains_key(scope.to_string_lossy().as_ref()))
        .then(|| walk(scope.to_path_buf(), &[]));
    let dirs = live.as_ref().unwrap_or(&index.dirs);
    let score = |name: &[u8]| -> Option<u32> {
        let at = contains(name, first)?;
        if !words[1..].iter().all(|w| contains(name, w).is_some()) {
            return None;
        }
        let stem = name.iter().rposition(|&b| b == b'.').filter(|&i| i > 0).unwrap_or(name.len());
        Some(match at {
            0 if stem == first.len() || name.len() == first.len() => 0,
            0 => 1,
            _ if !name[at - 1].is_ascii_alphanumeric() => 2,
            _ => 3,
        })
    };
    let mut hits: Vec<(u32, usize, String)> = dirs
        .par_iter()
        .filter(|(dir, _)| whole || Path::new(&***dir).starts_with(scope))
        .flat_map_iter(|(dir, names)| {
            names.iter().filter_map(move |(_, name)| {
                let rank = match names.ascii || name.is_ascii() {
                    true => score(name),
                    false => score(fold(&String::from_utf8_lossy(name)).as_bytes()),
                }?;
                let path = format!("{}/{}", dir.trim_end_matches('/'), String::from_utf8_lossy(name));
                Some((rank, path.len(), path))
            })
        })
        .collect();
    hits.par_sort_unstable();
    hits.truncate(limit);
    hits.into_iter().map(|(_, _, p)| p).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn finds_ranks_and_stays_fresh() {
        let dir = crate::testdir("index");
        fs::create_dir_all(dir.join("work/Big.app/Contents")).unwrap();
        fs::create_dir_all(dir.join("skipme")).unwrap();
        for f in ["work/report.pdf", "work/Annual Report 2026.pdf", "work/Perché no.txt", "work/.report", "skipme/report"] {
            fs::write(dir.join(f), "").unwrap();
        }
        fs::write(dir.join("work/Big.app/Contents/report"), "").unwrap();
        build(vec![dir.clone()], vec![dir.join("skipme")]);
        let find = |q: &str| -> Vec<String> {
            let strip = |p: String| p[dir.to_str().unwrap().len() + 1..].to_string();
            search(q, &dir, 100).into_iter().map(strip).collect()
        };
        assert_eq!(find("REPORT"), ["work/report.pdf", "work/Annual Report 2026.pdf"]);
        assert_eq!(find("2026 annual"), ["work/Annual Report 2026.pdf"]);
        assert_eq!(find("perche"), ["work/Perché no.txt"]);
        assert_eq!(find("  "), Vec::<String>::new());
        assert_eq!(search("report", &dir.join("other"), 9).len(), 0);

        fs::create_dir_all(dir.join("work/new/deeper")).unwrap();
        fs::write(dir.join("work/new/deeper/fresh.txt"), "").unwrap();
        fs::remove_file(dir.join("work/report.pdf")).unwrap();
        touch(&dir.join("work"));
        assert_eq!(find("fresh"), ["work/new/deeper/fresh.txt"]);
        assert_eq!(find("report").len(), 1);
        fs::remove_dir_all(dir.join("work/new")).unwrap();
        touch(&dir.join("work/new"));
        touch(&dir.join("work"));
        assert!(find("fresh").is_empty() && find("deeper").is_empty());
        touch(&dir.join("skipme"));
        assert_eq!(find("report").len(), 1);
        assert_eq!(search("report", &dir.join("skipme"), 9).len(), 1);

        let file = dir.join("saved");
        save(&file).unwrap();
        *INDEX.write().unwrap() = Index::default();
        let everywhere = || search("annual", Path::new("/"), 9).len();
        assert_eq!(everywhere(), 0);
        load(&file).unwrap();
        assert_eq!(everywhere(), 1);
        // A damaged file must not crash anything.
        fs::write(&file, [MAGIC, &[255, 255, 255, 255, 1]].concat()).unwrap();
        load(&file).unwrap();
        fs::write(&file, "junk").unwrap();
        assert!(load(&file).is_err());
    }
}
