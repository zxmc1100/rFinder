//! ZIP, RAR, 7z and tar browsed as folders, through the libarchive that ships with macOS.

use crate::list::{DIR, FILE, HIDDEN, Listing, Raw, SYMLINK, UNKNOWN_SIZE, cpath};
use crate::ops::Job;
use std::collections::{BTreeMap, HashSet};
use std::ffi::{CStr, OsStr, c_char, c_int, c_void};
use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Component, Path, PathBuf};
use std::sync::{Arc, Mutex, Once};
use std::time::{Duration, SystemTime};

#[link(name = "archive")]
unsafe extern "C" {
    fn archive_read_new() -> *mut c_void;
    fn archive_read_support_filter_all(a: *mut c_void) -> c_int;
    fn archive_read_support_format_all(a: *mut c_void) -> c_int;
    fn archive_read_open_filename(a: *mut c_void, path: *const c_char, block: usize) -> c_int;
    fn archive_read_next_header(a: *mut c_void, entry: *mut *mut c_void) -> c_int;
    fn archive_read_data(a: *mut c_void, buf: *mut c_void, len: usize) -> isize;
    fn archive_read_free(a: *mut c_void) -> c_int;
    fn archive_error_string(a: *mut c_void) -> *const c_char;
    fn archive_entry_pathname_utf8(e: *mut c_void) -> *const c_char;
    fn archive_entry_pathname(e: *mut c_void) -> *const c_char;
    fn archive_entry_symlink(e: *mut c_void) -> *const c_char;
    fn archive_entry_size(e: *mut c_void) -> i64;
    fn archive_entry_mtime(e: *mut c_void) -> i64;
    fn archive_entry_filetype(e: *mut c_void) -> u16;
    fn archive_entry_perm(e: *mut c_void) -> u16;
}

const WARN: c_int = -20;
const EOF: c_int = 1;

struct Reader(*mut c_void);

impl Drop for Reader {
    fn drop(&mut self) {
        unsafe { archive_read_free(self.0) };
    }
}

struct Entry {
    raw: *mut c_void,
    path: String,
    kind: u8,
    size: u64,
    mtime: i64,
}

impl Reader {
    fn open(path: &Path) -> io::Result<Self> {
        // libarchive converts names through the C locale, which starts out as plain ASCII.
        static LOCALE: Once = Once::new();
        LOCALE.call_once(|| unsafe {
            libc::setlocale(libc::LC_CTYPE, c"en_US.UTF-8".as_ptr());
        });
        let path = cpath(path)?;
        let r = Reader(unsafe { archive_read_new() });
        unsafe {
            archive_read_support_filter_all(r.0);
            archive_read_support_format_all(r.0);
            match archive_read_open_filename(r.0, path.as_ptr(), 1 << 17) {
                0 => Ok(r),
                _ => Err(r.error()),
            }
        }
    }

    fn error(&self) -> io::Error {
        let text = unsafe { archive_error_string(self.0) };
        if text.is_null() {
            return io::Error::other("the archive cannot be read");
        }
        io::Error::other(unsafe { CStr::from_ptr(text) }.to_string_lossy().into_owned())
    }

    fn next(&mut self) -> io::Result<Option<Entry>> {
        let mut raw = std::ptr::null_mut();
        match unsafe { archive_read_next_header(self.0, &raw mut raw) } {
            EOF => return Ok(None),
            r if r < WARN => return Err(self.error()),
            _ => {}
        }
        // SAFETY: the entry and its strings stay valid until the next header is read.
        unsafe {
            let name = match archive_entry_pathname_utf8(raw) {
                p if p.is_null() => archive_entry_pathname(raw),
                p => p,
            };
            let path = match name.is_null() {
                true => String::new(),
                false => CStr::from_ptr(name).to_string_lossy().into_owned(),
            };
            let kind = match u32::from(archive_entry_filetype(raw)) & 0o170000 {
                0o040000 => DIR,
                0o120000 => SYMLINK,
                _ if path.ends_with('/') => DIR,
                _ => FILE,
            };
            let size = archive_entry_size(raw).max(0) as u64;
            Ok(Some(Entry { raw, path, kind, size, mtime: archive_entry_mtime(raw) }))
        }
    }
}

/// The entry's path as plain components, or None when it tries to leave the folder.
fn clean(path: &str) -> Option<PathBuf> {
    let mut out = PathBuf::new();
    for c in Path::new(path).components() {
        match c {
            Component::Normal(n) => out.push(n),
            Component::CurDir | Component::RootDir => {}
            Component::ParentDir | Component::Prefix(_) => return None,
        }
    }
    (!out.as_os_str().is_empty()).then_some(out)
}

/// AppleDouble companions are bookkeeping, not files anyone put in the archive.
fn is_mac_metadata(path: &Path) -> bool {
    path.starts_with("__MACOSX")
}

type Tree = BTreeMap<PathBuf, (u8, u64, i64)>;

fn read_tree(path: &Path) -> io::Result<Tree> {
    let mut reader = Reader::open(path)?;
    let mut tree = Tree::new();
    while let Some(e) = reader.next()? {
        let Some(p) = clean(&e.path).filter(|p| !is_mac_metadata(p)) else { continue };
        // Many archives list files without their folders.
        let mut up = p.parent();
        while let Some(dir) = up.filter(|d| !d.as_os_str().is_empty()) {
            tree.entry(dir.to_path_buf()).or_insert((DIR, UNKNOWN_SIZE, e.mtime));
            up = dir.parent();
        }
        let size = if e.kind == DIR { UNKNOWN_SIZE } else { e.size };
        tree.insert(p, (e.kind, size, e.mtime));
    }
    Ok(tree)
}

/// One folder level inside an archive. The last archive stays parsed, so browsing it is instant.
pub fn list(archive: &Path, inner: &str) -> io::Result<Listing> {
    type Cached = (PathBuf, SystemTime, Arc<Tree>);
    static LAST: Mutex<Option<Cached>> = Mutex::new(None);
    let modified = fs::metadata(archive)?.modified()?;
    let hit = {
        let last = LAST.lock().unwrap_or_else(|e| e.into_inner());
        last.as_ref().filter(|(p, m, _)| p == archive && *m == modified).map(|(_, _, t)| t.clone())
    };
    let tree = match hit {
        Some(t) => t,
        None => {
            let t = Arc::new(read_tree(archive)?);
            *LAST.lock().unwrap_or_else(|e| e.into_inner()) = Some((archive.to_path_buf(), modified, t.clone()));
            t
        }
    };
    let here = Path::new(inner);
    // join("") would leave a slash at the end, and nothing would find the items by their path.
    let mut l = if inner.is_empty() { Listing::of(archive) } else { Listing::of(&archive.join(inner)) };
    for (p, &(kind, size, mtime)) in tree.iter().filter(|(p, _)| p.parent() == Some(here)) {
        let name = p.file_name().unwrap_or_default().as_bytes();
        let flags = if name.starts_with(b".") { HIDDEN } else { 0 };
        l.push(&Raw { name, kind, size, mtime, btime: mtime, added: mtime, flags, ..Raw::default() }, 0);
    }
    l.finish();
    Ok(l)
}

/// Extracts `inner` paths (all when empty) into the existing folder `dest`. A selected
/// item lands directly in `dest`, whatever its depth. Returns the top-level items made.
pub fn extract(archive: &Path, inner: &[String], dest: &Path, job: &Job) -> io::Result<Vec<PathBuf>> {
    let mut wanted: Vec<(PathBuf, PathBuf)> = Vec::new();
    for p in inner.iter().map(PathBuf::from) {
        wanted.push((p.parent().unwrap_or(Path::new("")).to_path_buf(), p));
    }
    let place = |p: &Path| -> Option<PathBuf> {
        if wanted.is_empty() {
            return Some(p.to_path_buf());
        }
        let (base, _) = wanted.iter().find(|(_, w)| p.starts_with(w))?;
        p.strip_prefix(base).ok().map(Path::to_path_buf)
    };

    let tree = read_tree(archive)?;
    let picked = tree.iter().filter(|(p, _)| place(p).is_some());
    let (files, bytes) = picked
        .filter(|(_, (kind, ..))| *kind != DIR)
        .fold((0, 0u64), |(n, b), (_, (_, size, _))| (n + 1, b.saturating_add(*size)));
    job.begin("extracting", files, bytes);

    let quarantine = quarantine(archive);
    let mut tops: BTreeMap<PathBuf, PathBuf> = BTreeMap::new();
    let mut made: HashSet<PathBuf> = HashSet::new();
    let mut links = Vec::new();
    let mut dirs = Vec::new();
    let result = (|| {
        let mut reader = Reader::open(archive)?;
        while let Some(e) = reader.next()? {
            if !job.proceed() {
                return Ok(());
            }
            let Some(rel) = clean(&e.path).filter(|p| !is_mac_metadata(p)).and_then(|p| place(&p)) else { continue };
            let mut parts = rel.components();
            let top = PathBuf::from(parts.next().map(|c| c.as_os_str()).unwrap_or_default());
            let target = tops.entry(top.clone()).or_insert_with(|| crate::ops::unique(&dest.join(&top)));
            let rest = parts.as_path();
            let out = if rest.as_os_str().is_empty() { target.clone() } else { target.join(rest) };
            let parent = if e.kind == DIR { Some(out.as_path()) } else { out.parent() };
            if let Some(dir) = parent.filter(|d| *d != dest && !made.contains(*d)) {
                fs::create_dir_all(dir)?;
                made.insert(dir.to_path_buf());
            }
            let mtime = SystemTime::UNIX_EPOCH + Duration::from_secs(e.mtime.max(0) as u64);
            match e.kind {
                DIR => {
                    set_quarantine(&out, quarantine.as_deref());
                    dirs.push((out, mtime));
                }
                SYMLINK => {
                    let to = unsafe { archive_entry_symlink(e.raw) };
                    if !to.is_null() {
                        let to = unsafe { CStr::from_ptr(to) }.to_bytes();
                        links.push((PathBuf::from(OsStr::from_bytes(to)), out));
                    }
                }
                _ => {
                    job.file_started(out.file_name().unwrap_or_default());
                    let mode = u32::from(unsafe { archive_entry_perm(e.raw) }) & 0o777;
                    let mode = if mode == 0 { 0o644 } else { mode | 0o600 };
                    let file = OpenOptions::new().write(true).create_new(true).mode(mode).open(&out)?;
                    let whole = write_data(&reader, &file, job);
                    if !matches!(whole, Ok(true)) {
                        let _ = fs::remove_file(&out);
                    }
                    if !whole? {
                        return Ok(());
                    }
                    let _ = file.set_modified(mtime);
                    set_quarantine(&out, quarantine.as_deref());
                    job.file_done();
                }
            }
        }
        // Last, so no archived file can be written through a link the archive brought along.
        for (to, at) in &links {
            std::os::unix::fs::symlink(to, at)?;
            job.file_done();
        }
        for (dir, mtime) in dirs.iter().rev() {
            let _ = File::open(dir).and_then(|f| f.set_modified(*mtime));
        }
        Ok(())
    })();
    let created: Vec<PathBuf> = tops.into_values().filter(|p| fs::symlink_metadata(p).is_ok()).collect();
    match result {
        Ok(()) => Ok(created),
        Err(e) => {
            // A half-extracted archive is worse than none. Everything here was made just now.
            for p in created {
                let _ = if p.is_dir() && !p.is_symlink() { fs::remove_dir_all(&p) } else { fs::remove_file(&p) };
            }
            Err(e)
        }
    }
}

/// False when the job was cancelled halfway.
fn write_data(reader: &Reader, mut file: &File, job: &Job) -> io::Result<bool> {
    let mut buf = vec![0u8; 1 << 18];
    loop {
        match unsafe { archive_read_data(reader.0, buf.as_mut_ptr().cast(), buf.len()) } {
            0 => return Ok(true),
            n if n < 0 => return Err(reader.error()),
            n => {
                file.write_all(&buf[..n as usize])?;
                job.add_bytes(n as u64);
                if !job.proceed() {
                    return Ok(false);
                }
            }
        }
    }
}

const QUARANTINE: &CStr = c"com.apple.quarantine";

/// The "downloaded from the internet" mark. Extracted files must keep it or Gatekeeper is bypassed.
fn quarantine(archive: &Path) -> Option<Vec<u8>> {
    let path = cpath(archive).ok()?;
    let mut buf = vec![0u8; 1024];
    let n = unsafe { libc::getxattr(path.as_ptr(), QUARANTINE.as_ptr(), buf.as_mut_ptr().cast(), buf.len(), 0, 0) };
    (n > 0).then(|| {
        buf.truncate(n as usize);
        buf
    })
}

fn set_quarantine(path: &Path, value: Option<&[u8]>) {
    if let (Some(v), Ok(p)) = (value, cpath(path)) {
        unsafe { libc::setxattr(p.as_ptr(), QUARANTINE.as_ptr(), v.as_ptr().cast(), v.len(), 0, libc::XATTR_NOFOLLOW) };
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ops::{State, Work, forget, status, submit};
    use std::process::Command;

    fn names(l: &Listing) -> Vec<String> {
        l.entries.iter().map(|e| String::from_utf8_lossy(l.name(e)).into_owned()).collect()
    }

    fn run(work: Work) -> crate::ops::Status {
        let id = submit(work);
        loop {
            let s = status(id).unwrap();
            if !matches!(s.state, State::Waiting | State::Running | State::Paused) {
                forget(id);
                return s;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
    }

    /// RAR5 with stored files: nothing on macOS can create one, so build it by hand.
    fn rar5(files: &[(&str, &[u8])]) -> Vec<u8> {
        fn crc(b: &[u8]) -> u32 {
            !b.iter().fold(!0u32, |c, &x| (0..8).fold(c ^ u32::from(x), |c, _| (c >> 1) ^ (0xEDB8_8320 & (c & 1).wrapping_neg())))
        }
        fn block(body: &[u8]) -> Vec<u8> {
            let mut sized = vec![body.len() as u8];
            sized.extend(body);
            [crc(&sized).to_le_bytes().to_vec(), sized].concat()
        }
        let mut out = b"Rar!\x1a\x07\x01\x00".to_vec();
        out.extend(block(&[1, 0, 0]));
        for (name, data) in files {
            let mut h = vec![2, 2, data.len() as u8, 4, data.len() as u8, 0o244, 0x83, 0x02];
            h.extend(crc(data).to_le_bytes());
            h.extend([0, 1, name.len() as u8]);
            h.extend(name.as_bytes());
            out.extend(block(&h));
            out.extend(*data);
        }
        out.extend(block(&[5, 0, 0]));
        out
    }

    #[test]
    fn browses_and_extracts_every_format() {
        let dir = crate::testdir("archive");
        let src = dir.join("Album");
        fs::create_dir_all(src.join("deep/er")).unwrap();
        fs::write(src.join("perché.txt"), "ciao").unwrap();
        fs::write(src.join("deep/er/x.bin"), vec![7u8; 300_000]).unwrap();
        for (ext, format) in [("zip", "zip"), ("7z", "7zip"), ("tar.gz", "gnutar")] {
            let file = dir.join(format!("a.{ext}"));
            let gz = if ext == "tar.gz" { "-cz" } else { "-c" };
            let mut tar = Command::new("bsdtar");
            tar.current_dir(&dir).args([gz, "--format", format, "-f"]).arg(&file).arg("Album");
            assert!(tar.status().unwrap().success());
            assert_eq!(names(&list(&file, "").unwrap()), ["Album"], "{ext}");
            assert_eq!(list(&file, "Album").unwrap().entries.len(), 2, "{ext}");
            let deep = list(&file, "Album/deep/er").unwrap();
            assert_eq!((names(&deep), deep.entries[0].size), (vec!["x.bin".to_string()], 300_000), "{ext}");

            let dest = dir.join(format!("out-{ext}"));
            fs::create_dir(&dest).unwrap();
            let all = Work::Extract { archive: file.clone(), inner: vec![], dest: dest.clone() };
            let s = run(all.clone());
            assert_eq!((s.state, s.files_done), (State::Done, 2), "{ext} {:?}", s.errors);
            assert_eq!(fs::read_to_string(dest.join("Album/perché.txt")).unwrap(), "ciao");
            assert_eq!(run(all).created, [dest.join("Album 2")]);
            let one = Work::Extract { archive: file, inner: vec!["Album/deep/er".into()], dest: dest.clone() };
            assert_eq!(run(one).created, [dest.join("er")]);
            assert_eq!(fs::read(dest.join("er/x.bin")).unwrap().len(), 300_000);
        }
    }

    #[test]
    fn reads_rar() {
        let dir = crate::testdir("rar");
        let file = dir.join("a.rar");
        fs::write(&file, rar5(&[("docs/hi.txt", b"hello"), ("top.txt", b"top")])).unwrap();
        assert_eq!(names(&list(&file, "").unwrap()), ["docs", "top.txt"]);
        assert_eq!(list(&file, "").unwrap().parents, [file.to_string_lossy()]);
        let s = run(Work::Extract { archive: file, inner: vec!["docs".into()], dest: dir.clone() });
        assert_eq!(s.state, State::Done, "{:?}", s.errors);
        assert_eq!(fs::read_to_string(dir.join("docs/hi.txt")).unwrap(), "hello");
    }

    #[test]
    fn hostile_archives_stay_inside_and_keep_quarantine() {
        let dir = crate::testdir("evil");
        // A ustar file: link "esc" -> outside, then a file written through it, then "../up".
        fn member(name: &str, kind: u8, link: &str, data: &[u8]) -> Vec<u8> {
            let mut h = vec![0u8; 512];
            h[..name.len()].copy_from_slice(name.as_bytes());
            h[100..107].copy_from_slice(b"0000644");
            h[124..135].copy_from_slice(format!("{:011o}", data.len()).as_bytes());
            h[136..147].copy_from_slice(b"00000000000");
            h[156] = kind;
            h[157..157 + link.len()].copy_from_slice(link.as_bytes());
            h[257..265].copy_from_slice(b"ustar\x0000");
            h[148..156].fill(b' ');
            let sum: u32 = h.iter().map(|&b| u32::from(b)).sum();
            h[148..155].copy_from_slice(format!("{sum:06o}\0").as_bytes());
            h.extend(data);
            h.resize(h.len().next_multiple_of(512), 0);
            h
        }
        let outside = dir.join("outside");
        let dest = dir.join("dest");
        fs::create_dir_all(&outside).unwrap();
        fs::create_dir_all(&dest).unwrap();
        let tar = [
            member("p/esc", b'2', outside.to_str().unwrap(), b""),
            member("p/esc/pwned", b'0', "", b"x"),
            member("../up", b'0', "", b"x"),
            member("ok.txt", b'0', "", b"fine"),
            vec![0; 1024],
        ];
        let file = dir.join("evil.tar");
        fs::write(&file, tar.concat()).unwrap();
        set_quarantine(&file, Some(b"0081;0;Safari;"));
        let s = run(Work::Extract { archive: file.clone(), inner: vec![], dest: dest.clone() });
        assert_eq!(s.state, State::Failed, "link and folder share a name, so it must refuse");
        assert_eq!(fs::read_dir(&outside).unwrap().count(), 0);
        assert!(!dir.join("up").exists());
        assert_eq!(fs::read_dir(&dest).unwrap().count(), 0);

        run(Work::Extract { archive: file, inner: vec!["ok.txt".into()], dest: dest.clone() });
        assert_eq!(quarantine(&dest.join("ok.txt")).as_deref(), Some(&b"0081;0;Safari;"[..]));
    }
}
