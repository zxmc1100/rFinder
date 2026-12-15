//! Measures the engine on its own. `bench.sh` compares it, and the app, with Finder.

use rfengine::list::{Group, Listing, Sort, View};
use rfengine::ops::{self, State, Work};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

fn main() -> std::io::Result<()> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    match args[..] {
        ["make", dir, count, bytes] => make(Path::new(dir), count.parse().unwrap(), bytes.parse().unwrap()),
        ["copy", src, dst] => copy(src.into(), dst.into(), false),
        ["copy", src, dst, "--verify"] => copy(src.into(), dst.into(), true),
        ["list", dir] => list(Path::new(dir)),
        ["index", dir, query] => index(dir.into(), query),
        _ => {
            eprintln!("rf-bench make DIR COUNT BYTES | copy SRC DST [--verify] | list DIR | index DIR QUERY");
            std::process::exit(2);
        }
    }
}

fn ms(d: Duration) -> f64 {
    d.as_secs_f64() * 1000.0
}

fn make(dir: &Path, count: usize, bytes: usize) -> std::io::Result<()> {
    std::fs::create_dir_all(dir)?;
    for i in 0..count {
        std::fs::write(dir.join(format!("file {i}.{}", ["txt", "jpg", "pdf", "md"][i % 4])), vec![i as u8; bytes])?;
    }
    Ok(())
}

fn copy(src: PathBuf, dst: PathBuf, verify: bool) -> std::io::Result<()> {
    let start = Instant::now();
    let id = ops::submit(Work::Copy { pairs: vec![(src, dst)], verify });
    let status = loop {
        let s = ops::status(id).unwrap();
        if matches!(s.state, State::Done | State::Failed) {
            break s;
        }
        std::thread::sleep(Duration::from_millis(1));
    };
    println!("{:.0}", ms(start.elapsed()));
    eprintln!("{:?}, {} files, {} errors", status.state, status.files_done, status.errors.len());
    Ok(())
}

fn list(dir: &Path) -> std::io::Result<()> {
    let mut times = Vec::new();
    for _ in 0..5 {
        let start = Instant::now();
        let mut l = Listing::read(dir)?;
        let read = start.elapsed();
        l.arrange(&View {
            sort: Sort::Name,
            ascending: true,
            folders_first: false,
            show_hidden: false,
            group: Group::None,
            kind_ranks: &[],
        });
        times.push((start.elapsed(), read, l.order.len()));
    }
    times.sort();
    let (total, read, count) = times[2];
    println!("{:.0}", ms(total));
    eprintln!("{count} items: read {:.1} ms, sorted after {:.1} ms (median of 5)", ms(read), ms(total));
    Ok(())
}

fn index(dir: PathBuf, query: &str) -> std::io::Result<()> {
    let start = Instant::now();
    let library = dir.join("Library");
    let names = rfengine::index::build(vec![dir], vec![library]);
    println!("{:.0}", ms(start.elapsed()));
    let start = Instant::now();
    let hits = rfengine::index::search(query, Path::new("/"), 5000).len();
    eprintln!("{names} names; “{query}” found {hits} in {:.1} ms", ms(start.elapsed()));
    Ok(())
}
