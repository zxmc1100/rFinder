//! The job queue: copy, move, extract and delete, one job at a time, files in
//! parallel. Nothing here ever overwrites an existing file.

use crate::archive;
use crate::list::{self, DIR, OTHER, SYMLINK, UNKNOWN_SIZE, cpath};
use rayon::prelude::*;
use serde::Serialize;
use std::collections::{HashMap, HashSet};
use std::ffi::{OsStr, c_char, c_int, c_void};
use std::fs::{self, File};
use std::io;
use std::os::fd::AsRawFd;
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering::Relaxed};
use std::sync::{Arc, Condvar, LazyLock, Mutex, MutexGuard, mpsc};

const MAX_ERRORS: usize = 100;
/// Past four threads APFS metadata is the limit for clones; real copies gain up to eight.
const THREADS: usize = 8;

const METADATA: u32 = 7;
const ALL: u32 = 15;
const EXCL: u32 = 1 << 17;
const NOFOLLOW: u32 = 3 << 18;

unsafe extern "C" {
    fn clonefile(src: *const c_char, dst: *const c_char, flags: u32) -> c_int;
    fn copyfile(src: *const c_char, dst: *const c_char, state: *mut c_void, flags: u32) -> c_int;
    fn copyfile_state_alloc() -> *mut c_void;
    fn copyfile_state_free(state: *mut c_void) -> c_int;
    fn copyfile_state_set(state: *mut c_void, key: u32, value: *const c_void) -> c_int;
    fn copyfile_state_get(state: *mut c_void, key: u32, value: *mut c_void) -> c_int;
    fn renamex_np(src: *const c_char, dst: *const c_char, flags: u32) -> c_int;
}

#[derive(Clone)]
pub enum Work {
    /// (source, destination) pairs. An existing destination folder is merged into.
    Copy { pairs: Vec<(PathBuf, PathBuf)>, verify: bool },
    Move { pairs: Vec<(PathBuf, PathBuf)>, verify: bool },
    /// `inner` paths of an archive (empty = everything) into `dest`.
    Extract { archive: PathBuf, inner: Vec<String>, dest: PathBuf },
    Delete { paths: Vec<PathBuf> },
}

#[derive(Clone, Copy, PartialEq, Debug, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum State {
    Waiting,
    Running,
    Paused,
    Done,
    Failed,
    Cancelled,
}

#[derive(Clone, Serialize)]
pub struct Status {
    pub id: u64,
    pub state: State,
    pub phase: &'static str,
    pub current: String,
    pub files: u64,
    pub files_done: u64,
    pub bytes: u64,
    pub bytes_done: u64,
    pub errors: Vec<String>,
    /// What undo must remove: top-level items, or single files when merged into a folder.
    pub created: Vec<PathBuf>,
    pub moved: Vec<(PathBuf, PathBuf)>,
}

pub struct Job {
    work: Work,
    status: Mutex<Status>,
    files_done: AtomicU64,
    bytes_done: AtomicU64,
    pause: Mutex<bool>,
    resumed: Condvar,
    cancel: AtomicBool,
    no_clone: AtomicBool,
}

struct Queue {
    jobs: Mutex<HashMap<u64, Arc<Job>>>,
    sender: Mutex<mpsc::Sender<Arc<Job>>>,
    next: AtomicU64,
}

static POOL: LazyLock<rayon::ThreadPool> =
    LazyLock::new(|| rayon::ThreadPoolBuilder::new().num_threads(THREADS).build().expect("copy threads"));

static QUEUE: LazyLock<Queue> = LazyLock::new(|| {
    let (sender, receiver) = mpsc::channel::<Arc<Job>>();
    std::thread::spawn(move || receiver.iter().for_each(|job| job.run()));
    Queue { jobs: Mutex::default(), sender: Mutex::new(sender), next: AtomicU64::new(1) }
});

/// A panicked worker must not take the whole app down with it.
fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

pub fn submit(work: Work) -> u64 {
    let id = QUEUE.next.fetch_add(1, Relaxed);
    let job = Arc::new(Job {
        work,
        status: Mutex::new(Status {
            id,
            state: State::Waiting,
            phase: "waiting",
            current: String::new(),
            files: 0,
            files_done: 0,
            bytes: 0,
            bytes_done: 0,
            errors: Vec::new(),
            created: Vec::new(),
            moved: Vec::new(),
        }),
        files_done: AtomicU64::new(0),
        bytes_done: AtomicU64::new(0),
        pause: Mutex::new(false),
        resumed: Condvar::new(),
        cancel: AtomicBool::new(false),
        no_clone: AtomicBool::new(false),
    });
    lock(&QUEUE.jobs).insert(id, job.clone());
    // A move within one volume is only a rename; it must not wait behind a big copy.
    if matches!(&job.work, Work::Move { pairs, .. } if pairs.iter().all(|(s, d)| same_volume(s, d))) {
        std::thread::spawn(move || job.run());
    } else {
        lock(&QUEUE.sender).send(job).expect("queue thread lives as long as the app");
    }
    id
}

fn job(id: u64) -> Option<Arc<Job>> {
    lock(&QUEUE.jobs).get(&id).cloned()
}

pub fn status(id: u64) -> Option<Status> {
    let job = job(id)?;
    let mut s = lock(&job.status).clone();
    s.files_done = job.files_done.load(Relaxed);
    s.bytes_done = job.bytes_done.load(Relaxed);
    if s.state == State::Running && *lock(&job.pause) {
        s.state = State::Paused;
    }
    Some(s)
}

pub fn set_paused(id: u64, paused: bool) {
    if let Some(job) = job(id) {
        *lock(&job.pause) = paused;
        job.resumed.notify_all();
    }
}

pub fn cancel(id: u64) {
    if let Some(job) = job(id) {
        job.cancel.store(true, Relaxed);
        set_paused(id, false);
    }
}

pub fn forget(id: u64) {
    lock(&QUEUE.jobs).remove(&id);
}

fn same_volume(src: &Path, dst: &Path) -> bool {
    use std::os::unix::fs::MetadataExt;
    let dev = |p: &Path| fs::symlink_metadata(p).map(|m| m.dev()).ok();
    let parent = dst.parent().and_then(dev);
    parent.is_some() && dev(src) == parent && !dst.is_dir()
}

/// "name 2.ext", "name 3.ext", … the way Finder keeps both.
pub fn unique(path: &Path) -> PathBuf {
    if fs::symlink_metadata(path).is_err() {
        return path.to_path_buf();
    }
    let name = path.file_name().unwrap_or_default().to_string_lossy().into_owned();
    let (stem, ext) = match name.rfind('.') {
        Some(i) if i > 0 => name.split_at(i),
        _ => (name.as_str(), ""),
    };
    let (base, first) = match stem.rsplit_once(' ') {
        // Two digits at most: "report 2024" is a year, not a copy number.
        Some((b, n)) if !b.is_empty() && n.len() < 3 && !n.starts_with('0') && n.parse::<u32>().is_ok() => {
            (b, n.parse::<u32>().unwrap_or(1) + 1)
        }
        _ => (stem, 2),
    };
    (first..)
        .map(|n| path.with_file_name(format!("{base} {n}{ext}")))
        .find(|p| fs::symlink_metadata(p).is_err())
        .expect("some number is free")
}

struct Item {
    src: PathBuf,
    dst: PathBuf,
    size: u64,
    kind: u8,
    pair: usize,
}

impl Job {
    /// Blocks while paused; false once cancelled.
    pub fn proceed(&self) -> bool {
        let mut paused = lock(&self.pause);
        while *paused && !self.cancelled() {
            paused = self.resumed.wait(paused).unwrap_or_else(|e| e.into_inner());
        }
        !self.cancelled()
    }

    fn cancelled(&self) -> bool {
        self.cancel.load(Relaxed)
    }

    fn fail(&self, path: &Path, e: &io::Error) {
        // A full disk fails every remaining file the same way.
        if e.raw_os_error() == Some(libc::ENOSPC) {
            self.cancel.store(true, Relaxed);
        }
        let errors = &mut lock(&self.status).errors;
        if errors.len() < MAX_ERRORS {
            errors.push(format!("{}: {e}", path.display()));
        }
    }

    pub fn add_bytes(&self, n: u64) {
        self.bytes_done.fetch_add(n, Relaxed);
    }

    pub fn begin(&self, phase: &'static str, files: u64, bytes: u64) {
        let mut s = lock(&self.status);
        (s.phase, s.files, s.bytes) = (phase, files, bytes);
    }

    pub fn file_started(&self, name: &OsStr) {
        lock(&self.status).current = name.to_string_lossy().into_owned();
    }

    pub fn file_done(&self) {
        self.files_done.fetch_add(1, Relaxed);
    }

    fn run(&self) {
        lock(&self.status).state = State::Running;
        if self.proceed() {
            match &self.work {
                Work::Copy { pairs, verify } => self.copy(pairs, *verify, false),
                Work::Move { pairs, verify } => self.relocate(pairs, *verify),
                Work::Extract { archive, inner, dest } => self.extract(archive, inner, dest),
                Work::Delete { paths } => self.delete(paths),
            }
        }
        let mut s = lock(&self.status);
        s.state = match (s.errors.is_empty(), self.cancelled()) {
            (false, _) => State::Failed,
            (true, true) => State::Cancelled,
            (true, false) => State::Done,
        };
    }

    fn relocate(&self, pairs: &[(PathBuf, PathBuf)], verify: bool) {
        let mut across = Vec::new();
        for (src, dst) in pairs {
            // Undoing a merge puts files back into a folder that the merge emptied and removed.
            if let Some(parent) = dst.parent() {
                let _ = fs::create_dir_all(parent);
            }
            let renamed = cpath(src).and_then(|s| Ok((s, cpath(dst)?))).and_then(|(s, d)| {
                match unsafe { renamex_np(s.as_ptr(), d.as_ptr(), libc::RENAME_EXCL) } {
                    0 => Ok(()),
                    _ => Err(io::Error::last_os_error()),
                }
            });
            match renamed {
                Ok(()) => lock(&self.status).moved.push((src.clone(), dst.clone())),
                Err(e) if e.raw_os_error() == Some(libc::EXDEV) => across.push((src.clone(), dst.clone())),
                Err(e) if e.raw_os_error() == Some(libc::EEXIST) && dst.is_dir() && src.is_dir() => {
                    across.push((src.clone(), dst.clone()));
                }
                Err(e) => self.fail(src, &e),
            }
        }
        if !across.is_empty() {
            self.copy(&across, verify, true);
        }
    }

    fn copy(&self, pairs: &[(PathBuf, PathBuf)], verify: bool, remove_source: bool) {
        self.begin("scanning", 0, 0);
        let failed: Vec<AtomicBool> = pairs.iter().map(|_| AtomicBool::new(false)).collect();
        let (mut dirs, mut files) = (Vec::new(), Vec::new());
        for (pair, (src, dst)) in pairs.iter().enumerate() {
            if let Err(e) = self.collect(src, dst, pair, &mut dirs, &mut files, &failed) {
                failed[pair].store(true, Relaxed);
                self.fail(src, &e);
            }
        }
        let bytes = files.iter().map(|f| f.size).sum();
        self.begin("copying", files.len() as u64, bytes);

        // Folders first, with the final permissions applied last: they may be read-only.
        let merging: Vec<bool> = pairs.iter().map(|(_, dst)| dst.is_dir()).collect();
        let mut made_dirs: Vec<&Item> = Vec::new();
        for d in &dirs {
            match fs::create_dir(&d.dst) {
                Ok(()) => made_dirs.push(d),
                Err(_) if merging[d.pair] && d.dst.is_dir() => {}
                Err(e) => {
                    failed[d.pair].store(true, Relaxed);
                    self.fail(&d.dst, &e);
                }
            }
        }

        let made_files: Mutex<Vec<(&Item, PathBuf)>> = Mutex::default();
        POOL.install(|| {
            files.par_iter().with_max_len(64).for_each(|f| {
                if !self.proceed() {
                    return;
                }
                self.file_started(f.src.file_name().unwrap_or_default());
                // Merging keeps both versions instead of replacing the one already there.
                let dst = if merging[f.pair] { unique(&f.dst) } else { f.dst.clone() };
                let result = self.copy_file(f, &dst).and_then(|()| match verify && f.kind != SYMLINK {
                    true => self.check(&f.src, &dst),
                    false => Ok(()),
                });
                match result {
                    Ok(()) => {
                        lock(&made_files).push((f, dst));
                        self.file_done();
                    }
                    Err(_) if self.cancelled() => {}
                    Err(e) => {
                        failed[f.pair].store(true, Relaxed);
                        self.fail(&f.src, &e);
                    }
                }
            });
        });
        let made_files = made_files.into_inner().unwrap_or_else(|e| e.into_inner());

        if self.cancelled() {
            // Only what this job created; folders go only if nothing else is in them.
            made_files.par_iter().for_each(|(_, dst)| drop(fs::remove_file(dst)));
            made_dirs.iter().rev().for_each(|d| drop(fs::remove_dir(&d.dst)));
            return;
        }
        for d in made_dirs.iter().rev() {
            if let (Ok(s), Ok(t)) = (cpath(&d.src), cpath(&d.dst)) {
                unsafe { copyfile(s.as_ptr(), t.as_ptr(), std::ptr::null_mut(), METADATA | NOFOLLOW) };
            }
        }
        if remove_source {
            self.begin("removing originals", files.len() as u64, bytes);
            // Exactly the files that were copied, so anything added meanwhile survives.
            made_files
                .par_iter()
                .filter(|(f, _)| !failed[f.pair].load(Relaxed))
                .for_each(|(f, _)| {
                    if let Err(e) = fs::remove_file(&f.src) {
                        self.fail(&f.src, &e);
                    }
                });
            for d in dirs.iter().rev().filter(|d| !failed[d.pair].load(Relaxed)) {
                let _ = fs::remove_dir(&d.src);
            }
        }
        // For a merge, undo needs the new folders whole and only the files outside them.
        let new_dirs: HashSet<&Path> = made_dirs.iter().map(|d| d.dst.as_path()).collect();
        let outermost = |dst: &Path| dst.parent().is_none_or(|p| !new_dirs.contains(p));
        let mut s = lock(&self.status);
        for (i, (src, dst)) in pairs.iter().enumerate() {
            if merging[i] {
                let whole = made_dirs.iter().filter(|d| d.pair == i).map(|d| (d.src.clone(), d.dst.clone()));
                let single = made_files.iter().filter(|(f, _)| f.pair == i).map(|(f, dst)| (f.src.clone(), dst.clone()));
                let mine = whole.chain(single).filter(|(_, dst)| outermost(dst));
                match remove_source && !failed[i].load(Relaxed) {
                    true => s.moved.extend(mine),
                    false => s.created.extend(mine.map(|(_, dst)| dst)),
                }
            } else if remove_source && !failed[i].load(Relaxed) {
                s.moved.push((src.clone(), dst.clone()));
            } else if fs::symlink_metadata(dst).is_ok() {
                s.created.push(dst.clone());
            }
        }
    }

    fn collect(
        &self,
        src: &Path,
        dst: &Path,
        pair: usize,
        dirs: &mut Vec<Item>,
        files: &mut Vec<Item>,
        failed: &[AtomicBool],
    ) -> io::Result<()> {
        use std::os::unix::fs::FileTypeExt;
        let meta = fs::symlink_metadata(src)?;
        let t = meta.file_type();
        if !t.is_dir() {
            if t.is_socket() || t.is_fifo() || t.is_block_device() || t.is_char_device() {
                return Err(io::Error::other("not a regular file"));
            }
            let kind = if t.is_symlink() { SYMLINK } else { list::FILE };
            files.push(Item { src: src.into(), dst: dst.into(), size: meta.len(), kind, pair });
            return Ok(());
        }
        let real = |p: &Path| p.canonicalize();
        let target = dst.parent().map(real).transpose()?.unwrap_or_default();
        if target.starts_with(real(src)?) {
            return Err(io::Error::other("a folder cannot be copied into itself"));
        }
        let mut stack = vec![(src.to_path_buf(), dst.to_path_buf())];
        while let Some((s, d)) = stack.pop() {
            if !self.proceed() {
                return Ok(());
            }
            dirs.push(Item { src: s.clone(), dst: d.clone(), size: 0, kind: DIR, pair });
            let listed = list::scan(&s, |raw| {
                let name = OsStr::from_bytes(raw.name);
                let (src, dst) = (s.join(name), d.join(name));
                match raw.kind {
                    DIR => stack.push((src, dst)),
                    // Sockets and pipes carry no data worth copying.
                    OTHER => {}
                    kind => {
                        let size = if raw.size == UNKNOWN_SIZE { 0 } else { raw.size };
                        files.push(Item { src, dst, size, kind, pair });
                    }
                }
            });
            if let Err(e) = listed {
                failed[pair].store(true, Relaxed);
                self.fail(&s, &e);
            }
        }
        Ok(())
    }

    fn copy_file(&self, f: &Item, dst: &Path) -> io::Result<()> {
        let (s, d) = (cpath(&f.src)?, cpath(dst)?);
        if !self.no_clone.load(Relaxed) {
            if unsafe { clonefile(s.as_ptr(), d.as_ptr(), 1) } == 0 {
                self.add_bytes(f.size);
                return Ok(());
            }
            let e = io::Error::last_os_error();
            match e.raw_os_error() {
                Some(libc::ENOTSUP | libc::EXDEV) => self.no_clone.store(true, Relaxed),
                _ => return Err(e),
            }
        }
        struct Progress<'a> {
            job: &'a Job,
            seen: u64,
        }
        extern "C" fn on_progress(
            what: c_int,
            stage: c_int,
            state: *mut c_void,
            _src: *const c_char,
            _dst: *const c_char,
            ctx: *mut c_void,
        ) -> c_int {
            const COPY_DATA: c_int = 4;
            const PROGRESS: c_int = 4;
            const QUIT: c_int = 2;
            const COPIED: u32 = 8;
            if what != COPY_DATA || stage != PROGRESS {
                // Errors must stop the copy; everything else continues.
                return if stage == 3 { QUIT } else { 0 };
            }
            // SAFETY: `ctx` is the Progress below, alive for the whole copyfile call.
            let p = unsafe { &mut *ctx.cast::<Progress>() };
            let mut copied: i64 = 0;
            unsafe { copyfile_state_get(state, COPIED, (&raw mut copied).cast()) };
            p.job.add_bytes((copied as u64).saturating_sub(p.seen));
            p.seen = p.seen.max(copied as u64);
            if p.job.proceed() { 0 } else { QUIT }
        }
        let mut progress = Progress { job: self, seen: 0 };
        let (ok, e) = unsafe {
            let state = copyfile_state_alloc();
            copyfile_state_set(state, 6, on_progress as *const c_void);
            copyfile_state_set(state, 7, (&raw mut progress).cast());
            let r = copyfile(s.as_ptr(), d.as_ptr(), state, ALL | EXCL | NOFOLLOW);
            let e = io::Error::last_os_error();
            copyfile_state_free(state);
            (r == 0, e)
        };
        if !ok {
            // EEXIST means the file there is not ours.
            if e.raw_os_error() != Some(libc::EEXIST) {
                let _ = fs::remove_file(dst);
            }
            return Err(if self.cancelled() { io::ErrorKind::Interrupted.into() } else { e });
        }
        self.add_bytes(f.size.saturating_sub(progress.seen));
        Ok(())
    }

    /// Re-reads both files and compares BLAKE3 checksums. The copy is read past the cache.
    fn check(&self, src: &Path, dst: &Path) -> io::Result<()> {
        let hash = |p: &Path| -> io::Result<blake3::Hash> {
            let f = File::open(p)?;
            unsafe { libc::fcntl(f.as_raw_fd(), libc::F_NOCACHE, 1) };
            let mut h = blake3::Hasher::new();
            h.update_reader(f)?;
            Ok(h.finalize())
        };
        if hash(src)? == hash(dst)? {
            return Ok(());
        }
        let _ = fs::remove_file(dst);
        Err(io::Error::other("the copy does not match the original"))
    }

    fn extract(&self, archive: &Path, inner: &[String], dest: &Path) {
        match archive::extract(archive, inner, dest, self) {
            Ok(created) if self.cancelled() => {
                for p in created {
                    let _ = if p.is_dir() && !p.is_symlink() { fs::remove_dir_all(&p) } else { fs::remove_file(&p) };
                }
            }
            Ok(created) => lock(&self.status).created = created,
            Err(e) => self.fail(archive, &e),
        }
    }

    fn delete(&self, paths: &[PathBuf]) {
        self.begin("deleting", paths.len() as u64, 0);
        for p in paths {
            if !self.proceed() {
                return;
            }
            self.file_started(p.file_name().unwrap_or_default());
            let result = match fs::symlink_metadata(p) {
                Ok(m) if m.is_dir() => fs::remove_dir_all(p),
                Ok(_) => fs::remove_file(p),
                Err(e) => Err(e),
            };
            match result {
                Ok(()) => self.file_done(),
                Err(e) => self.fail(p, &e),
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::{PermissionsExt, symlink};
    use std::time::Duration;

    pub fn wait(id: u64) -> Status {
        loop {
            let s = status(id).unwrap();
            if !matches!(s.state, State::Waiting | State::Running | State::Paused) {
                forget(id);
                return s;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
    }

    fn tree(dir: &Path) -> PathBuf {
        let src = dir.join("src");
        fs::create_dir_all(src.join("sub/locked")).unwrap();
        fs::write(src.join("a.txt"), "alpha").unwrap();
        fs::write(src.join("sub/b.txt"), "beta").unwrap();
        fs::write(src.join("sub/locked/c.txt"), "gamma").unwrap();
        symlink("a.txt", src.join("link")).unwrap();
        fs::set_permissions(src.join("sub/locked"), PermissionsExt::from_mode(0o555)).unwrap();
        src
    }

    #[test]
    fn copies_verifies_and_never_overwrites() {
        let dir = crate::testdir("copy");
        let src = tree(&dir);
        let dst = dir.join("dst");
        let s = wait(submit(Work::Copy { pairs: vec![(src.clone(), dst.clone())], verify: true }));
        assert_eq!((s.state, s.files, s.files_done, s.bytes_done), (State::Done, 4, 4, s.bytes), "{:?}", s.errors);
        assert_eq!(s.created, [dst.clone()]);
        assert_eq!(fs::read_to_string(dst.join("sub/locked/c.txt")).unwrap(), "gamma");
        assert_eq!(fs::read_link(dst.join("link")).unwrap(), Path::new("a.txt"));
        assert_eq!(fs::metadata(dst.join("sub/locked")).unwrap().permissions().mode() & 0o777, 0o555);

        // Merging into a folder keeps both versions.
        fs::write(src.join("a.txt"), "newer").unwrap();
        let only_a = vec![(src.join("a.txt"), dst.join("a.txt"))];
        let s = wait(submit(Work::Copy { pairs: only_a, verify: false }));
        assert_eq!(s.state, State::Failed);
        assert_eq!(fs::read_to_string(dst.join("a.txt")).unwrap(), "alpha");
        fs::remove_dir_all(dst.join("sub")).ok();
        let s = wait(submit(Work::Copy { pairs: vec![(src.clone(), dst.clone())], verify: false }));
        assert!(s.created.contains(&dst.join("a 2.txt")), "{:?} {:?}", s.created, s.errors);
        assert_eq!(fs::read_to_string(dst.join("a.txt")).unwrap(), "alpha");

        let s = wait(submit(Work::Copy { pairs: vec![(src.clone(), src.join("sub/self"))], verify: false }));
        assert_eq!(s.state, State::Failed);
        assert!(!src.join("sub/self").exists());
    }

    #[test]
    fn moves_and_refuses_to_replace() {
        let dir = crate::testdir("move");
        let src = tree(&dir);
        let dst = dir.join("moved");
        let s = wait(submit(Work::Move { pairs: vec![(src.clone(), dst.clone())], verify: false }));
        assert_eq!((s.state, s.moved.len()), (State::Done, 1));
        assert!(!src.exists() && dst.join("sub/b.txt").exists());
        fs::write(dir.join("x"), "1").unwrap();
        fs::write(dir.join("y"), "2").unwrap();
        let s = wait(submit(Work::Move { pairs: vec![(dir.join("x"), dir.join("y"))], verify: false }));
        assert_eq!(s.state, State::Failed);
        assert_eq!(fs::read_to_string(dir.join("y")).unwrap(), "2");
    }

    #[test]
    fn move_across_volumes_path_removes_only_copied_files() {
        let dir = crate::testdir("xmove");
        let src = tree(&dir);
        fs::set_permissions(src.join("sub/locked"), PermissionsExt::from_mode(0o755)).unwrap();
        fs::create_dir(dir.join("into")).unwrap();
        fs::write(dir.join("into/a.txt"), "keep").unwrap();
        // Moving onto an existing folder merges, through the same copy-then-remove path.
        let s = wait(submit(Work::Move { pairs: vec![(src.clone(), dir.join("into"))], verify: true }));
        assert_eq!(s.state, State::Done, "{:?}", s.errors);
        assert!(!src.exists());
        assert_eq!(fs::read_to_string(dir.join("into/a.txt")).unwrap(), "keep");
        assert_eq!(fs::read_to_string(dir.join("into/a 2.txt")).unwrap(), "alpha");
        // The new folder moves back in one piece, next to the two loose items.
        assert_eq!(s.moved.len(), 3, "{:?}", s.moved);
        let back = s.moved.into_iter().map(|(a, b)| (b, a)).collect();
        assert_eq!(wait(submit(Work::Move { pairs: back, verify: false })).state, State::Done);
        assert_eq!(fs::read_to_string(src.join("sub/locked/c.txt")).unwrap(), "gamma");
        assert_eq!(fs::read_dir(dir.join("into")).unwrap().count(), 1);
    }

    #[test]
    fn pause_resume_and_cancel() {
        let dir = crate::testdir("pause");
        let src = dir.join("many");
        fs::create_dir(&src).unwrap();
        for i in 0..3000 {
            fs::write(src.join(format!("{i}")), "x").unwrap();
        }
        let id = submit(Work::Copy { pairs: vec![(src.clone(), dir.join("out"))], verify: false });
        set_paused(id, true);
        std::thread::sleep(Duration::from_millis(100));
        let before = status(id).unwrap().files_done;
        std::thread::sleep(Duration::from_millis(100));
        let s = status(id).unwrap();
        assert!(s.files_done == before && before < 3000, "{before}");
        set_paused(id, false);
        assert_eq!(wait(id).files_done, 3000);

        let id = submit(Work::Copy { pairs: vec![(src.clone(), dir.join("out2"))], verify: false });
        cancel(id);
        assert_eq!(wait(id).state, State::Cancelled);
        assert!(!dir.join("out2").exists());
        assert_eq!(fs::read_dir(&src).unwrap().count(), 3000);
    }

    #[test]
    fn keeps_both_like_finder() {
        let dir = crate::testdir("unique");
        for n in ["a.txt", "a 2.txt", "b", "report 2024.pdf"] {
            fs::write(dir.join(n), "").unwrap();
        }
        let name = |n: &str| unique(&dir.join(n)).file_name().unwrap().to_string_lossy().into_owned();
        assert_eq!([name("a.txt"), name("b"), name("new"), name("a 2.txt")], ["a 3.txt", "b 2", "new", "a 3.txt"]);
        assert_eq!(name("report 2024.pdf"), "report 2024 2.pdf");
    }
}
