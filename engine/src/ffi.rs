//! C interface used by the AppKit shell; the declarations are in include/rfengine.h.
//! Listings are handles read entry by entry, because folders get huge. The rest is JSON.

use crate::list::{Group, Listing, Sort, View};
use crate::ops::{self, Work};
use crate::{archive, index, list, rename, rules, trash};
use serde::Deserialize;
use serde_json::json;
use std::ffi::{CStr, CString, OsStr, c_char};
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::ptr;
use std::sync::atomic::{AtomicBool, Ordering::Relaxed};

/// SAFETY: every `*const c_char` the shell passes is a NUL-terminated string that outlives the call.
unsafe fn path<'a>(s: *const c_char) -> &'a Path {
    Path::new(OsStr::from_bytes(unsafe { CStr::from_ptr(s) }.to_bytes()))
}

unsafe fn text<'a>(s: *const c_char) -> &'a str {
    unsafe { CStr::from_ptr(s) }.to_str().unwrap_or_default()
}

fn string(v: serde_json::Value) -> *mut c_char {
    CString::new(v.to_string()).map_or(ptr::null_mut(), CString::into_raw)
}

fn result(r: std::io::Result<serde_json::Value>) -> *mut c_char {
    string(r.map_or_else(|e| json!({ "error": e.to_string() }), |v| json!({ "ok": v })))
}

fn bad_json(e: serde_json::Error) -> std::io::Error {
    std::io::Error::other(e)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn rf_string_free(s: *mut c_char) {
    if !s.is_null() {
        drop(unsafe { CString::from_raw(s) });
    }
}

unsafe fn listing(r: std::io::Result<Listing>, error: *mut *mut c_char) -> *mut Listing {
    match r {
        Ok(l) => Box::into_raw(Box::new(l)),
        Err(e) => {
            let code = e.raw_os_error().unwrap_or(0);
            unsafe { *error = string(json!({ "code": code, "message": e.to_string() })) };
            ptr::null_mut()
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn rf_list(dir: *const c_char, error: *mut *mut c_char) -> *mut Listing {
    unsafe { listing(Listing::read(path(dir)), error) }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn rf_list_archive(
    file: *const c_char,
    inner: *const c_char,
    error: *mut *mut c_char,
) -> *mut Listing {
    unsafe { listing(archive::list(path(file), text(inner)), error) }
}

/// `paths` is a JSON array of absolute paths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rf_list_paths(paths: *const c_char) -> *mut Listing {
    let paths: Vec<String> = serde_json::from_str(unsafe { text(paths) }).unwrap_or_default();
    Box::into_raw(Box::new(Listing::from_paths(&paths)))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn rf_list_search(query: *const c_char, scope: *const c_char, limit: u32) -> *mut Listing {
    let hits = unsafe { index::search(text(query), path(scope), limit as usize) };
    Box::into_raw(Box::new(Listing::from_paths(&hits)))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn rf_listing_free(l: *mut Listing) {
    drop(unsafe { Box::from_raw(l) });
}

#[repr(C)]
pub struct RfView {
    sort: u8,
    ascending: bool,
    folders_first: bool,
    show_hidden: bool,
    /// 0 none, 1 kind, 2 date modified, 3 size
    group: u8,
    bounds: *const i64,
    bounds_len: u32,
    kind_ranks: *const u32,
    kind_ranks_len: u32,
}

/// Sorts and filters; returns how many entries are visible.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rf_listing_arrange(l: *mut Listing, v: *const RfView) -> u32 {
    unsafe fn slice<'a, T>(p: *const T, len: u32) -> &'a [T] {
        if p.is_null() { &[] } else { unsafe { std::slice::from_raw_parts(p, len as usize) } }
    }
    let (l, v) = unsafe { (&mut *l, &*v) };
    let bounds = unsafe { slice(v.bounds, v.bounds_len) };
    l.arrange(&View {
        sort: match v.sort {
            1 => Sort::Modified,
            2 => Sort::Size,
            3 => Sort::Kind,
            4 => Sort::Created,
            5 => Sort::Added,
            _ => Sort::Name,
        },
        ascending: v.ascending,
        folders_first: v.folders_first,
        show_hidden: v.show_hidden,
        group: match v.group {
            1 => Group::Kind,
            2 => Group::Modified(bounds),
            3 => Group::Size(bounds),
            _ => Group::None,
        },
        kind_ranks: unsafe { slice(v.kind_ranks, v.kind_ranks_len) },
    });
    l.order.len() as u32
}

#[repr(C)]
pub struct RfEntry {
    name: *const u8,
    name_len: u32,
    parent: *const u8,
    parent_len: u32,
    /// Stays the same when the listing is sorted differently.
    id: u32,
    /// Equal for entries with the same extension and type; indexes `RfView::kind_ranks`.
    kind_slot: u32,
    size: u64,
    modified: i64,
    created: i64,
    added: i64,
    kind: u8,
    flags: u8,
    label: u8,
}

/// Entry at visible position `i`. Its strings live as long as the listing.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rf_listing_get(l: *const Listing, i: u32, out: *mut RfEntry) -> bool {
    let l = unsafe { &*l };
    let Some(&id) = l.order.get(i as usize) else { return false };
    let e = &l.entries[id as usize];
    let (name, parent) = (l.name(e), &l.parents[e.parent as usize]);
    let entry = RfEntry {
        name: name.as_ptr(),
        name_len: name.len() as u32,
        parent: parent.as_ptr(),
        parent_len: parent.len() as u32,
        id,
        kind_slot: e.kind_slot() as u32,
        size: e.size,
        modified: e.mtime,
        created: e.btime,
        added: e.added,
        kind: e.kind,
        flags: e.flags,
        label: e.label,
    };
    unsafe { out.write(entry) };
    true
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn rf_listing_set_size(l: *mut Listing, id: u32, size: u64) {
    if let Some(e) = unsafe { &mut *l }.entries.get_mut(id as usize) {
        e.size = size;
    }
}

/// JSON array of [group, first position].
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rf_listing_sections(l: *const Listing) -> *mut c_char {
    string(json!(unsafe { &*l }.sections))
}

/// SAFETY: `stop` stays valid until this returns.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rf_tree_size(dir: *const c_char, stop: *const bool) -> u64 {
    let stop = unsafe { AtomicBool::from_ptr(stop.cast_mut()) };
    list::tree_size(unsafe { path(dir) }, &|| stop.load(Relaxed))
}

#[derive(Deserialize)]
#[serde(rename_all = "lowercase", tag = "op")]
enum Request {
    Copy { pairs: Vec<(PathBuf, PathBuf)>, verify: bool },
    Move { pairs: Vec<(PathBuf, PathBuf)>, verify: bool },
    Extract { archive: PathBuf, inner: Vec<String>, dest: PathBuf },
    Delete { paths: Vec<PathBuf> },
}

/// Queues a job and returns its id, or 0 when the request is malformed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rf_job_submit(request: *const c_char) -> u64 {
    match serde_json::from_str(unsafe { text(request) }) {
        Ok(Request::Copy { pairs, verify }) => ops::submit(Work::Copy { pairs, verify }),
        Ok(Request::Move { pairs, verify }) => ops::submit(Work::Move { pairs, verify }),
        Ok(Request::Extract { archive, inner, dest }) => ops::submit(Work::Extract { archive, inner, dest }),
        Ok(Request::Delete { paths }) => ops::submit(Work::Delete { paths }),
        Err(_) => 0,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn rf_job_status(id: u64) -> *mut c_char {
    ops::status(id).map_or(ptr::null_mut(), |s| string(json!(s)))
}

#[unsafe(no_mangle)]
pub extern "C" fn rf_job_pause(id: u64, paused: bool) {
    ops::set_paused(id, paused);
}

#[unsafe(no_mangle)]
pub extern "C" fn rf_job_cancel(id: u64) {
    ops::cancel(id);
}

#[unsafe(no_mangle)]
pub extern "C" fn rf_job_forget(id: u64) {
    ops::forget(id);
}

/// The same path, or "name 2", "name 3", … when something is already there.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rf_unique(wanted: *const c_char) -> *mut c_char {
    let path = CString::new(ops::unique(unsafe { path(wanted) }).as_os_str().as_bytes());
    path.map_or(ptr::null_mut(), CString::into_raw)
}

/// Blocks until the index is ready; returns the number of names. Arguments are JSON arrays.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rf_index_build(roots: *const c_char, skip: *const c_char) -> u64 {
    let parse = |s| serde_json::from_str::<Vec<PathBuf>>(unsafe { text(s) }).unwrap_or_default();
    index::build(parse(roots), parse(skip)) as u64
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn rf_index_save(file: *const c_char) -> bool {
    index::save(unsafe { path(file) }).is_ok()
}

/// False when there is no usable saved index.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rf_index_load(file: *const c_char) -> bool {
    index::load(unsafe { path(file) }).is_ok()
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn rf_index_touch(dir: *const c_char) {
    index::touch(unsafe { path(dir) });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn rf_rules_plan(folder: *const c_char, rules: *const c_char, settle: i64) -> *mut c_char {
    let now = std::time::UNIX_EPOCH.elapsed().map_or(0, |d| d.as_secs() as i64);
    let plan = || {
        let rules: Vec<rules::Rule> = serde_json::from_str(unsafe { text(rules) }).map_err(bad_json)?;
        Ok(json!(rules::plan(unsafe { path(folder) }, &rules, now, settle)?))
    };
    result(plan())
}

/// `names` is a JSON array, `mode` a JSON object; the answer holds the new names.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rf_rename_plan(names: *const c_char, mode: *const c_char) -> *mut c_char {
    let plan = || {
        let names: Vec<String> = serde_json::from_str(unsafe { text(names) }).map_err(bad_json)?;
        let mode = serde_json::from_str(unsafe { text(mode) }).map_err(bad_json)?;
        Ok(json!(rename::plan(&names, &mode)))
    };
    result(plan())
}

/// `pairs` is a JSON array of [from, to]. With `dry_run` it only reports problems.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rf_rename_apply(pairs: *const c_char, dry_run: bool) -> *mut c_char {
    let apply = || {
        let pairs: Vec<(PathBuf, PathBuf)> = serde_json::from_str(unsafe { text(pairs) }).map_err(bad_json)?;
        match rename::problem(&pairs) {
            Some(why) => return Err(std::io::Error::other(why)),
            None if !dry_run => rename::apply(&pairs)?,
            None => {}
        }
        Ok(json!(null))
    };
    result(apply())
}

/// `store` is the .DS_Store of a Trash folder. Answers {name in the Trash: path it had, from the root of the disk}.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rf_trash_origins(store: *const c_char) -> *mut c_char {
    result(std::fs::read(unsafe { path(store) }).map(|data| json!(trash::origins(&data).unwrap_or_default())))
}
