//! Directory listing through getattrlistbulk(2): names, sizes and dates for a
//! whole folder in a handful of syscalls instead of one stat per file.

use crate::collate;
use rayon::prelude::*;
use std::collections::{HashMap, HashSet};
use std::ffi::CString;
use std::io;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::MetadataExt;
use std::path::Path;
use std::sync::LazyLock;

pub const FILE: u8 = 0;
pub const DIR: u8 = 1;
pub const SYMLINK: u8 = 2;
pub const OTHER: u8 = 3;

pub const HIDDEN: u8 = 1;
pub const ALIAS: u8 = 2;
pub const CUSTOM_ICON: u8 = 4;
/// Cloud placeholder: reading it would trigger a download.
pub const DATALESS: u8 = 8;
pub const BUNDLE: u8 = 16;
pub const HIDDEN_EXTENSION: u8 = 32;

pub const UNKNOWN_SIZE: u64 = u64::MAX;

const UF_HIDDEN: u32 = 0x8000;
const SF_DATALESS: u32 = 0x4000_0000;

const CMN_NAME: u32 = 0x1;
const CMN_DEVID: u32 = 0x2;
const CMN_OBJTYPE: u32 = 0x8;
const CMN_CRTIME: u32 = 0x200;
const CMN_MODTIME: u32 = 0x400;
const CMN_FNDRINFO: u32 = 0x4000;
const CMN_FLAGS: u32 = 0x4_0000;
const CMN_ADDEDTIME: u32 = 0x1000_0000;
const CMN_ERROR: u32 = 0x2000_0000;
const CMN_RETURNED: u32 = 0x8000_0000;
const FILE_TOTALSIZE: u32 = 0x2;

#[derive(Default)]
pub struct Raw<'a> {
    pub name: &'a [u8],
    pub kind: u8,
    pub flags: u8,
    pub label: u8,
    pub dev: i32,
    pub size: u64,
    pub mtime: i64,
    pub btime: i64,
    pub added: i64,
}

struct Fd(i32);
impl Drop for Fd {
    fn drop(&mut self) {
        unsafe { libc::close(self.0) };
    }
}

pub fn cpath(p: &Path) -> io::Result<CString> {
    CString::new(p.as_os_str().as_bytes()).map_err(|_| io::ErrorKind::InvalidInput.into())
}

/// Calls `f` for every entry of `dir`, in on-disk order.
pub fn scan(dir: &Path, mut f: impl FnMut(Raw)) -> io::Result<()> {
    let path = cpath(dir)?;
    let fd = unsafe { libc::open(path.as_ptr(), libc::O_RDONLY | libc::O_DIRECTORY | libc::O_CLOEXEC) };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    let fd = Fd(fd);
    let mut attrs: libc::attrlist = unsafe { std::mem::zeroed() };
    attrs.bitmapcount = 5;
    attrs.commonattr = CMN_RETURNED | CMN_ERROR | CMN_NAME | CMN_DEVID | CMN_OBJTYPE | CMN_CRTIME
        | CMN_MODTIME | CMN_FNDRINFO | CMN_FLAGS | CMN_ADDEDTIME;
    attrs.fileattr = FILE_TOTALSIZE;
    let mut buf: Vec<u64> = Vec::with_capacity(16 * 1024);
    loop {
        let n = unsafe {
            libc::getattrlistbulk(
                fd.0,
                (&raw mut attrs).cast(),
                buf.as_mut_ptr().cast(),
                buf.capacity() * 8,
                0,
            )
        };
        if n < 0 {
            let e = io::Error::last_os_error();
            if e.kind() == io::ErrorKind::Interrupted {
                continue;
            }
            return Err(e);
        }
        if n == 0 {
            return Ok(());
        }
        let mut p = buf.as_ptr().cast::<u8>();
        for _ in 0..n {
            // SAFETY: the kernel wrote `n` records, each starting with its own length.
            unsafe {
                let len = p.cast::<u32>().read_unaligned() as usize;
                if let Some(raw) = parse(p) {
                    f(raw);
                }
                p = p.add(len);
            }
        }
    }
}

/// SAFETY: `rec` must point at a record written by getattrlistbulk for the attributes in `scan`.
unsafe fn parse<'a>(rec: *const u8) -> Option<Raw<'a>> {
    unsafe {
        let common = rec.add(4).cast::<u32>().read_unaligned();
        let file = rec.add(16).cast::<u32>().read_unaligned();
        let mut p = rec.add(24);
        let mut raw = Raw { size: UNKNOWN_SIZE, ..Raw::default() };
        macro_rules! take {
            ($t:ty) => {{
                let v = p.cast::<$t>().read_unaligned();
                p = p.add(size_of::<$t>());
                v
            }};
        }
        if common & CMN_ERROR != 0 && take!(u32) != 0 && common & CMN_NAME == 0 {
            return None;
        }
        if common & CMN_NAME != 0 {
            let at = p;
            let offset = take!(i32);
            let len = take!(u32) as usize;
            raw.name = std::slice::from_raw_parts(at.offset(offset as isize), len.saturating_sub(1));
        }
        if common & CMN_DEVID != 0 {
            raw.dev = take!(i32);
        }
        if common & CMN_OBJTYPE != 0 {
            raw.kind = match take!(u32) {
                1 => FILE,
                2 => DIR,
                5 => SYMLINK,
                _ => OTHER,
            };
        }
        if common & CMN_CRTIME != 0 {
            raw.btime = take!([i64; 2])[0];
        }
        if common & CMN_MODTIME != 0 {
            raw.mtime = take!([i64; 2])[0];
        }
        if common & CMN_FNDRINFO != 0 {
            let info = take!([u8; 32]);
            let bits = u16::from_be_bytes([info[8], info[9]]);
            raw.label = ((bits >> 1) & 7) as u8;
            if bits & 0x8000 != 0 && raw.kind == FILE {
                raw.flags |= ALIAS;
            }
            if bits & 0x0400 != 0 {
                raw.flags |= CUSTOM_ICON;
            }
            if bits & 0x2000 != 0 && raw.kind == DIR {
                raw.flags |= BUNDLE;
            }
            if bits & 0x4000 != 0 {
                raw.flags |= HIDDEN;
            }
            if bits & 0x0010 != 0 {
                raw.flags |= HIDDEN_EXTENSION;
            }
        }
        if common & CMN_FLAGS != 0 {
            let flags = take!(u32);
            if flags & UF_HIDDEN != 0 {
                raw.flags |= HIDDEN;
            }
            if flags & SF_DATALESS != 0 {
                raw.flags |= DATALESS;
            }
        }
        if common & CMN_ADDEDTIME != 0 {
            raw.added = take!([i64; 2])[0];
        }
        if file & FILE_TOTALSIZE != 0 {
            raw.size = take!(i64) as u64;
        }
        let _ = p;
        if raw.name.first() == Some(&b'.') {
            raw.flags |= HIDDEN;
        }
        Some(raw)
    }
}

pub struct Entry {
    name: (u32, u32),
    key: (u32, u32),
    pub parent: u32,
    pub ext: u32,
    pub size: u64,
    pub mtime: i64,
    pub btime: i64,
    pub added: i64,
    pub kind: u8,
    pub flags: u8,
    pub label: u8,
}

impl Entry {
    /// Three slots per extension: file, folder, alias.
    pub fn kind_slot(&self) -> usize {
        let class = match self.kind {
            DIR => 1,
            SYMLINK => 2,
            _ if self.flags & ALIAS != 0 => 2,
            _ => 0,
        };
        self.ext as usize * 3 + class
    }
}

/// A folder's contents plus the order it is shown in. Search results and
/// archive folders use the same type, so every view handles them alike.
#[derive(Default)]
pub struct Listing {
    names: Vec<u8>,
    keys: Vec<u8>,
    pub entries: Vec<Entry>,
    pub parents: Vec<String>,
    /// Distinct lowercase extensions, numbered as they appear.
    ext_ids: HashMap<Vec<u8>, u32>,
    pub order: Vec<u32>,
    /// (group id, first position in `order`)
    pub sections: Vec<(u32, u32)>,
}

#[derive(Clone, Copy, PartialEq)]
pub enum Sort {
    Name,
    Modified,
    Size,
    Kind,
    Created,
    Added,
}

#[derive(Clone, Copy, PartialEq)]
pub enum Group<'a> {
    None,
    Kind,
    /// Descending lower bounds; group 0 is everything at or above the first.
    Modified(&'a [i64]),
    Size(&'a [i64]),
}

pub struct View<'a> {
    pub sort: Sort,
    pub ascending: bool,
    pub folders_first: bool,
    pub show_hidden: bool,
    pub group: Group<'a>,
    /// Display rank of each kind, indexed by `Entry::kind_slot`.
    pub kind_ranks: &'a [u32],
}

fn extension(name: &[u8]) -> &[u8] {
    match name.iter().rposition(|&b| b == b'.') {
        Some(i) if i > 0 && i + 1 < name.len() && name.len() - i <= 16 => &name[i + 1..],
        _ => b"",
    }
}

impl Listing {
    /// An empty listing for the folder `dir`.
    pub fn of(dir: &Path) -> Self {
        Listing { parents: vec![dir.to_string_lossy().into_owned()], ..Self::default() }
    }

    pub fn read(dir: &Path) -> io::Result<Self> {
        let mut l = Self::of(dir);
        scan(dir, |raw| l.push(&raw, 0))?;
        // Finder shows the system's own apps in one folder with the installed ones.
        if dir.starts_with("/Applications") {
            let system = Path::new("/System").join(dir.strip_prefix("/").unwrap_or(dir));
            let installed: HashSet<Vec<u8>> = l.entries.iter().map(|e| l.name(e).to_vec()).collect();
            l.parents.push(system.to_string_lossy().into_owned());
            let _ = scan(&system, |raw| {
                if !installed.contains(raw.name) {
                    l.push(&raw, 1);
                }
            });
        }
        l.finish();
        Ok(l)
    }

    /// Search results, Recents and tags: loose paths from anywhere. Vanished ones are dropped.
    pub fn from_paths(paths: &[String]) -> Self {
        let found: Vec<_> = paths
            .par_iter()
            .filter_map(|p| std::fs::symlink_metadata(p).ok().map(|m| (p, m)))
            .collect();
        let mut l = Self::default();
        let mut parents = HashMap::new();
        for (p, m) in found {
            let path = Path::new(p);
            let (Some(dir), Some(name)) = (path.parent(), path.file_name()) else { continue };
            let parent = *parents.entry(dir).or_insert_with(|| {
                l.parents.push(dir.to_string_lossy().into_owned());
                l.parents.len() as u32 - 1
            });
            let kind = match m.file_type() {
                t if t.is_dir() => DIR,
                t if t.is_symlink() => SYMLINK,
                t if t.is_file() => FILE,
                _ => OTHER,
            };
            let btime = m.created().ok().and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok());
            l.push(
                &Raw {
                    name: name.as_bytes(),
                    kind,
                    size: if kind == DIR { UNKNOWN_SIZE } else { m.len() },
                    mtime: m.mtime(),
                    btime: btime.map_or(0, |d| d.as_secs() as i64),
                    ..Raw::default()
                },
                parent,
            );
        }
        l.finish();
        l
    }

    pub fn push(&mut self, raw: &Raw, parent: u32) {
        let ext = extension(raw.name).to_ascii_lowercase();
        let next = self.ext_ids.len() as u32;
        let ext = *self.ext_ids.entry(ext).or_insert(next);
        let start = self.names.len() as u32;
        self.names.extend_from_slice(raw.name);
        self.entries.push(Entry {
            name: (start, self.names.len() as u32),
            key: (0, 0),
            parent,
            ext,
            size: raw.size,
            mtime: raw.mtime,
            btime: raw.btime,
            added: raw.added,
            kind: raw.kind,
            flags: raw.flags,
            label: raw.label,
        });
    }

    /// Builds the collation keys once, so every later sort is a plain byte compare.
    pub fn finish(&mut self) {
        self.order = (0..self.entries.len() as u32).collect();
        let keys: Vec<Vec<u8>> =
            self.entries.par_iter().with_min_len(1024).map(|e| collate::key(self.name(e))).collect();
        for (e, k) in self.entries.iter_mut().zip(keys) {
            let start = self.keys.len() as u32;
            self.keys.extend_from_slice(&k);
            e.key = (start, self.keys.len() as u32);
        }
    }

    pub fn name(&self, e: &Entry) -> &[u8] {
        &self.names[e.name.0 as usize..e.name.1 as usize]
    }

    fn key(&self, e: &Entry) -> &[u8] {
        &self.keys[e.key.0 as usize..e.key.1 as usize]
    }

    pub fn arrange(&mut self, v: &View) {
        let kind = |e: &Entry| v.kind_ranks.get(e.kind_slot()).copied().unwrap_or(0);
        let bucket = |bounds: &[i64], x: i64| bounds.partition_point(|&b| b > x) as u32;
        let group = |e: &Entry| match v.group {
            Group::None => 0,
            Group::Kind => kind(e),
            Group::Modified(b) => bucket(b, e.mtime),
            Group::Size(b) if e.size == UNKNOWN_SIZE => b.len() as u32 + 1,
            Group::Size(b) => bucket(b, e.size as i64),
        };
        let mut order: Vec<u32> = (0..self.entries.len() as u32)
            .filter(|&i| v.show_hidden || self.entries[i as usize].flags & HIDDEN == 0)
            .collect();
        order.par_sort_unstable_by(|&a, &b| {
            let (a, b) = (&self.entries[a as usize], &self.entries[b as usize]);
            let primary = match v.sort {
                Sort::Name => std::cmp::Ordering::Equal,
                Sort::Modified => a.mtime.cmp(&b.mtime),
                Sort::Created => a.btime.cmp(&b.btime),
                Sort::Added => a.added.cmp(&b.added),
                // Unknown folder sizes count as smallest.
                Sort::Size => a.size.wrapping_add(1).cmp(&b.size.wrapping_add(1)),
                Sort::Kind => kind(a).cmp(&kind(b)),
            };
            let by_name = || self.key(a).cmp(self.key(b)).then_with(|| self.name(a).cmp(self.name(b)));
            let sorted = match (v.sort, v.ascending) {
                (Sort::Name, true) => by_name(),
                (Sort::Name, false) => by_name().reverse(),
                (_, true) => primary.then_with(by_name),
                (_, false) => primary.reverse().then_with(by_name),
            };
            let folders = || match v.folders_first {
                true => (b.kind == DIR).cmp(&(a.kind == DIR)),
                false => std::cmp::Ordering::Equal,
            };
            group(a).cmp(&group(b)).then_with(folders).then(sorted)
        });
        let mut sections = Vec::new();
        if v.group != Group::None {
            for (pos, &i) in order.iter().enumerate() {
                let g = group(&self.entries[i as usize]);
                if sections.last().is_none_or(|&(last, _)| last != g) {
                    sections.push((g, pos as u32));
                }
            }
        }
        self.order = order;
        self.sections = sections;
    }
}

/// Threads that never hold up a sort.
fn background(threads: usize) -> rayon::ThreadPool {
    let low_priority = |_| unsafe {
        libc::pthread_set_qos_class_self_np(libc::qos_class_t::QOS_CLASS_UTILITY, 0);
    };
    rayon::ThreadPoolBuilder::new().num_threads(threads).start_handler(low_priority).build().expect("background threads")
}

/// The index walk touches every file, so it gets few threads and folder sizes on screen come first.
pub static INDEXING: LazyLock<rayon::ThreadPool> = LazyLock::new(|| background(2));

/// Total size of everything below `dir`, staying on its volume. `stop` aborts early.
pub fn tree_size(dir: &Path, stop: &(dyn Fn() -> bool + Sync)) -> u64 {
    let dev = std::fs::symlink_metadata(dir).map_or(0, |m| m.dev() as i32);
    fn walk(dir: &Path, dev: i32, stop: &(dyn Fn() -> bool + Sync)) -> u64 {
        if stop() {
            return 0;
        }
        let mut total = 0;
        let mut subdirs = Vec::new();
        let _ = scan(dir, |raw| {
            if raw.kind == DIR {
                if raw.dev == dev && raw.flags & DATALESS == 0 {
                    subdirs.push(dir.join(std::ffi::OsStr::from_bytes(raw.name)));
                }
            } else if raw.size != UNKNOWN_SIZE {
                total += raw.size;
            }
        });
        total + subdirs.par_iter().map(|d| walk(d, dev, stop)).sum::<u64>()
    }
    // Its own threads: in a shared pool a small folder isn't done until the thread that waits for it finishes whatever
    // part of a huge folder it picked up meanwhile.
    background(4).install(|| walk(dir, dev, stop))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn names(l: &Listing) -> Vec<String> {
        l.order.iter().map(|&i| String::from_utf8_lossy(l.name(&l.entries[i as usize])).into_owned()).collect()
    }

    fn view(sort: Sort, ascending: bool) -> View<'static> {
        View { sort, ascending, folders_first: false, show_hidden: false, group: Group::None, kind_ranks: &[] }
    }

    #[test]
    fn lists_sorts_groups_and_sizes() {
        let dir = crate::testdir("list");
        for (name, len) in [("img10.png", 10), ("IMG2.png", 3000), ("img1.png", 1), (".secret", 5)] {
            std::fs::write(dir.join(name), vec![0u8; len]).unwrap();
        }
        std::fs::create_dir(dir.join("Zeta")).unwrap();
        std::fs::write(dir.join("Zeta/inner"), [0u8; 100]).unwrap();

        let mut l = Listing::read(&dir).unwrap();
        l.arrange(&view(Sort::Name, true));
        assert_eq!(names(&l), ["img1.png", "IMG2.png", "img10.png", "Zeta"]);
        l.arrange(&view(Sort::Size, false));
        assert_eq!(names(&l), ["IMG2.png", "img10.png", "img1.png", "Zeta"]);
        l.arrange(&View { show_hidden: true, folders_first: true, ..view(Sort::Name, true) });
        assert_eq!(names(&l), ["Zeta", ".secret", "img1.png", "IMG2.png", "img10.png"]);
        l.arrange(&View { group: Group::Size(&[1000, 5]), ..view(Sort::Name, true) });
        assert_eq!(l.sections, [(0, 0), (1, 1), (2, 2), (3, 3)]);

        let e = l.entries.iter().find(|e| l.name(e) == b"IMG2.png").unwrap();
        assert_eq!((e.size, e.kind), (3000, FILE));
        let twin = l.entries.iter().find(|e| l.name(e) == b"img1.png").unwrap();
        assert_eq!(e.kind_slot(), twin.kind_slot());
        assert!(e.mtime > 1_700_000_000 && e.btime > 1_700_000_000 && e.added > 1_700_000_000);
        assert_eq!(tree_size(&dir, &|| false), 10 + 3000 + 1 + 5 + 100);
        assert!(Listing::read(&dir.join("nope")).is_err());

        let paths = [dir.join("img1.png"), dir.join("gone"), dir.join("Zeta/inner")];
        let mut l = Listing::from_paths(&paths.map(|p| p.to_string_lossy().into_owned()));
        l.arrange(&view(Sort::Name, true));
        assert_eq!(names(&l), ["img1.png", "inner"]);
        assert_eq!(l.parents.len(), 2);
    }
}
