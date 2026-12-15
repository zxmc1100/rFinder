//! Where the things in a Trash folder came from. macOS notes that in the folder's .DS_Store.

use std::collections::{HashMap, HashSet};

struct Reader<'a> {
    data: &'a [u8],
    at: usize,
}

impl<'a> Reader<'a> {
    fn bytes(&mut self, n: usize) -> Option<&'a [u8]> {
        let out = self.data.get(self.at..self.at.checked_add(n)?)?;
        self.at += n;
        Some(out)
    }

    fn number(&mut self) -> Option<usize> {
        Some(u32::from_be_bytes(self.bytes(4)?.try_into().ok()?) as usize)
    }

    fn text(&mut self) -> Option<String> {
        let n = self.number()?;
        let units: Vec<_> = self.bytes(n * 2)?.chunks(2).map(|c| u16::from_be_bytes([c[0], c[1]])).collect();
        Some(String::from_utf16_lossy(&units))
    }
}

/// Name in the Trash -> the path it had, counted from the root of its disk. None if the data is damaged.
pub fn origins(data: &[u8]) -> Option<HashMap<String, String>> {
    let reader = |at| Reader { data, at };
    let mut r = reader(4);
    if r.bytes(4)? != b"Bud1" {
        return None;
    }
    let mut r = reader(r.number()? + 4);
    let count = r.number()?;
    r.number()?;
    let blocks = (0..count.next_multiple_of(256)).map(|_| r.number()).collect::<Option<Vec<_>>>()?;
    // The low five bits of an address hold the size of the block.
    let block = |i: usize| blocks.get(i).map(|a| reader((a & !31) + 4));
    let mut tree = None;
    for _ in 0..r.number()? {
        let n = r.bytes(1)?[0] as usize;
        let (name, i) = (r.bytes(n)?, r.number()?);
        if name == b"DSDB" {
            tree = Some(i);
        }
    }
    let (mut folders, mut names) = (HashMap::new(), HashMap::new());
    let mut todo = vec![block(tree?)?.number()?];
    let mut seen = HashSet::new();
    while let Some(i) = todo.pop() {
        if !seen.insert(i) {
            return None;
        }
        let mut r = block(i)?;
        let last = r.number()?;
        if last != 0 {
            todo.push(last);
        }
        for _ in 0..r.number()? {
            if last != 0 {
                todo.push(r.number()?);
            }
            let item = r.text()?;
            let key = r.bytes(4)?;
            match r.bytes(4)? {
                b"ustr" => {
                    let value = r.text()?;
                    match key {
                        b"ptbL" => drop(folders.insert(item, value)),
                        b"ptbN" => drop(names.insert(item, value)),
                        _ => {}
                    }
                }
                b"blob" => {
                    let n = r.number()?;
                    r.bytes(n)?;
                }
                b"bool" => drop(r.bytes(1)?),
                b"comp" | b"dutc" => drop(r.bytes(8)?),
                _ => drop(r.bytes(4)?),
            }
        }
    }
    let path = |(item, folder): (String, String)| {
        let name = names.get(&item).unwrap_or(&item);
        let path = format!("{}/{name}", folder.trim_matches('/'));
        // The file can come from someone else's disk, so it may not point out of it.
        (!name.contains('/') && !path.split('/').any(|p| p == "..")).then_some((item, path))
    };
    Some(folders.into_iter().filter_map(path).collect())
}

#[cfg(test)]
mod tests {
    use super::*;

    const REAL: &[u8] = include_bytes!("../testdata/trash.dsstore");

    #[test]
    fn reads_what_macos_wrote() {
        let found = origins(REAL).unwrap();
        assert_eq!(found["a.txt"], "docs/sub/a.txt");
        assert_eq!(found["recycle4.txt"], "docs/sub/recycle4.txt");
        assert_eq!(found.len(), 13);
    }

    #[test]
    fn survives_damage() {
        for n in 0..REAL.len() {
            origins(&REAL[..n]);
        }
        for i in 0..REAL.len() {
            let mut bad = REAL.to_vec();
            bad[i] ^= 0xFF;
            origins(&bad);
        }
    }

    #[test]
    fn refuses_to_leave_the_disk() {
        let utf16 = |s: &str| s.encode_utf16().flat_map(u16::to_be_bytes).collect::<Vec<_>>();
        let (from, to) = (utf16("/docs/sub/"), utf16("/../../x/"));
        let mut bad = REAL.to_vec();
        for i in 0..bad.len() - from.len() {
            if bad[i..].starts_with(&from) {
                bad[i..i + to.len()].copy_from_slice(&to);
            }
        }
        assert!(origins(&bad).unwrap().is_empty());
    }
}
