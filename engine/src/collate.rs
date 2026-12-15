//! Finder's name order: case- and accent-insensitive, numbers by value,
//! punctuation before digits before letters.

use unicode_normalization::{UnicodeNormalization, char::is_combining_mark};

const PUNCTUATION: &[u8] = b" _-,;:!?.'\"()[]{}@*/\\&#%`^+<=>|~$";
const DIGITS: u8 = 0x40;

/// Lowercased and stripped of accents, so "perche" finds "Perché".
pub fn fold(s: &str) -> String {
    if s.is_ascii() {
        return s.to_ascii_lowercase();
    }
    s.nfd().filter(|c| !is_combining_mark(*c)).flat_map(char::to_lowercase).collect()
}

/// Byte-comparing two keys gives the order Finder would show the names in.
pub fn key(name: &[u8]) -> Vec<u8> {
    let folded = fold(&String::from_utf8_lossy(name));
    let b = folded.as_bytes();
    let mut out = Vec::with_capacity(b.len() + 4);
    let mut i = 0;
    while i < b.len() {
        if b[i].is_ascii_digit() {
            let end = b[i..].iter().position(|c| !c.is_ascii_digit()).map_or(b.len(), |n| i + n);
            let zeros = b[i..end].iter().take_while(|&&c| c == b'0').count();
            let digits = &b[i + zeros..end];
            out.extend([DIGITS, digits.len().min(255) as u8]);
            out.extend_from_slice(digits);
            i = end;
        } else {
            out.push(match PUNCTUATION.iter().position(|&p| p == b[i]) {
                Some(rank) => rank as u8 + 1,
                None => b[i],
            });
            i += 1;
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn finder_order() {
        let sorted = ["_x", "1.txt", "2.txt", "010.txt", "a b", "a-b", "a1", "Ab", "è", "file 9", "file 10", "Z"];
        let mut shuffled = sorted;
        shuffled.reverse();
        shuffled.sort_by_key(|s| key(s.as_bytes()));
        assert_eq!(shuffled, sorted);
        assert_eq!(fold("PERCHÉ"), "perche");
    }
}
