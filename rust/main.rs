// 1BRC in Rust — round 2: multi-threaded map, SWAR-ish name hashing,
// backward temperature parse, integer-exact ROUND_HALF_UP output.
// Std-only, no unsafe.
use std::fs::File;
use std::io::{Read, Seek, SeekFrom, Write};
use std::thread;
use std::convert::TryInto;

const BUF: usize = 1 << 22; // 4 MiB read buffer per worker
const FNV_OFF: u64 = 0xcbf29ce484222325;
const FNV_PRIME: u64 = 0x100000001b3;

#[derive(Clone, Copy)]
struct Entry {
    hash: u64,
    off: u32,
    len: u16,
    min: i16,
    max: i16,
    count: u32,
    sum: i64,
}

impl Entry {
    const EMPTY: Entry = Entry { hash: 0, off: 0, len: 0, min: 0, max: 0, count: 0, sum: 0 };
}

#[inline(always)]
fn mix(h: u64) -> u64 {
    h ^ (h >> 29)
}

struct Table {
    slots: Vec<Entry>,
    mask: usize,
    used: usize,
}

impl Table {
    fn new(cap: usize) -> Self {
        Table { slots: vec![Entry::EMPTY; cap], mask: cap - 1, used: 0 }
    }

    #[inline]
    fn record(&mut self, h: u64, name: &[u8], v: i32, arena: &mut Vec<u8>) {
        if self.used * 4 >= self.slots.len() * 3 {
            self.grow();
        }
        let mut i = (mix(h) as usize) & self.mask;
        loop {
            let e = &mut self.slots[i];
            if e.len == 0 {
                let off = arena.len() as u32;
                arena.extend_from_slice(name);
                *e = Entry {
                    hash: h,
                    off,
                    len: name.len() as u16,
                    min: v as i16,
                    max: v as i16,
                    count: 1,
                    sum: v as i64,
                };
                self.used += 1;
                return;
            }
            if e.hash == h {
                let s = e.off as usize;
                let l = e.len as usize;
                if &arena[s..s + l] == name {
                    e.sum += v as i64;
                    e.count += 1;
                    if v < e.min as i32 {
                        e.min = v as i16;
                    }
                    if v > e.max as i32 {
                        e.max = v as i16;
                    }
                    return;
                }
            }
            i = (i + 1) & self.mask;
        }
    }

    fn grow(&mut self) {
        let ncap = self.slots.len() * 2;
        let nmask = ncap - 1;
        let mut ns = vec![Entry::EMPTY; ncap];
        for e in &self.slots {
            if e.len == 0 {
                continue;
            }
            let mut i = (mix(e.hash) as usize) & nmask;
            while ns[i].len != 0 {
                i = (i + 1) & nmask;
            }
            ns[i] = *e;
        }
        self.slots = ns;
        self.mask = nmask;
    }
}

#[inline]
fn memchr(h: &[u8], n: u8) -> Option<usize> {
    h.iter().position(|&b| b == n)
}

#[inline(always)]
fn process_line(line: &[u8], table: &mut Table, arena: &mut Vec<u8>) {
    // find ';' and '\n' in one scan
    let mut semi = usize::MAX;
    let mut nl = line.len();
    for (i, &b) in line.iter().enumerate() {
        if b == b'\n' {
            nl = i;
            break;
        }
        if b == b';' && semi == usize::MAX {
            semi = i;
        }
    }
    if semi == usize::MAX {
        semi = nl; // malformed defensive fallback; never on valid input
    }
    let name = &line[..semi];

    // hash 8 bytes at a time to shorten the serial dependency chain
    let mut h = FNV_OFF;
    let mut ch = name.chunks_exact(8);
    for c in &mut ch {
        let w = u64::from_le_bytes(c.try_into().unwrap());
        h = (h ^ w).wrapping_mul(FNV_PRIME);
    }
    let r = ch.remainder();
    let mut ch2 = r.chunks_exact(2);
    for c in &mut ch2 {
        let w = u16::from_le_bytes(c.try_into().unwrap()) as u64;
        h = (h ^ w).wrapping_mul(FNV_PRIME);
    }
    for &b in ch2.remainder() {
        h = (h ^ b as u64).wrapping_mul(FNV_PRIME);
    }

    // temperature: [-]D[D].D — parse backwards from the fractional digit
    let tb = &line[semi + 1..nl];
    let n = tb.len();
    if n == 0 {
        return;
    }
    let mut v: i32 = (tb[n - 1].wrapping_sub(b'0')) as i32;
    let mut int_part: i32 = 0;
    let mut place: i32 = 1;
    let mut neg = false;
    if n >= 3 {
        for j in (0..n - 2).rev() {
            let b = tb[j];
            if b == b'-' {
                neg = true;
                break;
            }
            int_part += (b.wrapping_sub(b'0')) as i32 * place;
            place *= 10;
        }
    }
    v += int_part * 10;
    if neg {
        v = -v;
    }

    table.record(h, name, v, arena);
}

fn read_fill(f: &mut File, buf: &mut [u8]) -> usize {
    let mut filled = 0;
    while filled < buf.len() {
        match f.read(&mut buf[filled..]) {
            Ok(0) => break,
            Ok(r) => filled += r,
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => {}
            Err(e) => panic!("read error: {}", e),
        }
    }
    filled
}

// Worker owns every line whose START offset lies in [start, end).
fn worker(path: &str, start: usize, end: usize) -> (Table, Vec<u8>) {
    let mut table = Table::new(2048);
    let mut arena: Vec<u8> = Vec::with_capacity(16 * 1024);
    if start >= end {
        return (table, arena);
    }
    let mut f = File::open(path).expect("open input");
    // If the byte just before our region is not a newline, a line is in
    // progress across our boundary and belongs to the previous worker:
    // skip through its end. If it IS a newline (or start == 0), we own
    // the line that starts exactly at `start`.
    let mut skip = false;
    if start > 0 {
        let mut one = [0u8; 1];
        f.seek(SeekFrom::Start((start - 1) as u64)).unwrap();
        f.read_exact(&mut one).unwrap();
        skip = one[0] != b'\n';
        f.seek(SeekFrom::Start(start as u64)).unwrap();
    }
    let mut buf = vec![0u8; BUF];
    let mut carry: Vec<u8> = Vec::new(); // partial line spanning buffer reads
    let mut base = start as u64; // absolute offset of buf[0]
    let mut done = false;
    'read: loop {
        let n = read_fill(&mut f, &mut buf);
        if n == 0 {
            break;
        }
        let mut i = 0usize;
        if skip {
            match memchr(&buf[..n], b'\n') {
                Some(k) => {
                    i = k + 1;
                    skip = false;
                }
                None => {
                    base += n as u64;
                    continue 'read;
                }
            }
        }
        while i < n {
            match memchr(&buf[i..n], b'\n') {
                Some(k) => {
                    let ls = base as i64 + i as i64 - carry.len() as i64;
                    if ls >= end as i64 {
                        done = true;
                        break;
                    }
                    let e = i + k;
                    if carry.is_empty() {
                        process_line(&buf[i..e], &mut table, &mut arena);
                    } else {
                        let mut lb = std::mem::take(&mut carry);
                        lb.extend_from_slice(&buf[i..e]);
                        process_line(&lb, &mut table, &mut arena);
                        carry = lb;
                        carry.clear();
                    }
                    i = e + 1;
                }
                None => {
                    let ls = base as i64 + i as i64 - carry.len() as i64;
                    if ls >= end as i64 {
                        done = true;
                        break;
                    }
                    carry.extend_from_slice(&buf[i..n]);
                    i = n;
                }
            }
        }
        if done {
            break 'read;
        }
        base += n as u64;
    }
    // File ended mid-line: process the trailing line (no '\n').
    if !carry.is_empty() {
        process_line(&carry, &mut table, &mut arena);
    }
    (table, arena)
}

fn merge(dst: &mut Table, da: &mut Vec<u8>, src: &Table, sa: &[u8]) {
    while (dst.used + src.used) * 4 >= dst.slots.len() * 3 {
        dst.grow();
    }
    for e in &src.slots {
        if e.len == 0 {
            continue;
        }
        let s = e.off as usize;
        let l = e.len as usize;
        let name = &sa[s..s + l];
        let mut i = (mix(e.hash) as usize) & dst.mask;
        loop {
            let d = &mut dst.slots[i];
            if d.len == 0 {
                let off = da.len() as u32;
                da.extend_from_slice(name);
                *d = Entry {
                    hash: e.hash,
                    off,
                    len: e.len,
                    min: e.min,
                    max: e.max,
                    count: e.count,
                    sum: e.sum,
                };
                dst.used += 1;
                break;
            }
            if d.hash == e.hash {
                let ds = d.off as usize;
                let dl = d.len as usize;
                if &da[ds..ds + dl] == name {
                    d.sum += e.sum;
                    d.count += e.count;
                    if e.min < d.min {
                        d.min = e.min;
                    }
                    if e.max > d.max {
                        d.max = e.max;
                    }
                    break;
                }
            }
            i = (i + 1) & dst.mask;
        }
    }
}

fn push_tenths(out: &mut Vec<u8>, v: i16) {
    if v < 0 {
        out.push(b'-');
    }
    let a = (v as i16).unsigned_abs() as u32; // 0..=999
    if a >= 100 {
        out.push(b'0' + (a / 100) as u8);
        out.push(b'0' + ((a / 10) % 10) as u8);
    } else {
        out.push(b'0' + (a / 10) as u8);
    }
    out.push(b'.');
    out.push(b'0' + (a % 10) as u8);
}

// mean = sum_tenths / count, printed as ROUND_HALF_UP to 2 decimals,
// sign preserved (tiny negative sums print "-0.00", matching the GT).
fn push_cents(out: &mut Vec<u8>, sum: i64, cnt: i64) {
    if sum < 0 {
        out.push(b'-');
    }
    let a = sum.unsigned_abs() as u128;
    let c = cnt as u128;
    let cents = ((a * 200 + c * 10) / (c * 20)) as u64;
    let ip = cents / 100;
    let fp = (cents % 100) as u8;
    if ip == 0 {
        out.push(b'0');
    } else {
        let mut tmp = [0u8; 8];
        let mut m = ip;
        let mut k = 0;
        while m > 0 {
            tmp[k] = b'0' + (m % 10) as u8;
            m /= 10;
            k += 1;
        }
        for d in tmp[..k].iter().rev() {
            out.push(*d);
        }
    }
    out.push(b'.');
    out.push(b'0' + fp / 10);
    out.push(b'0' + fp % 10);
}

fn main() {
    let path = match std::env::args().nth(1) {
        Some(p) => p,
        None => {
            eprintln!("usage: 1brc <measurements.txt>");
            std::process::exit(2);
        }
    };
    let size = std::fs::metadata(&path).map(|m| m.len() as usize).unwrap_or(0);
    let nthreads = thread::available_parallelism().map(|n| n.get()).unwrap_or(4).max(1);
    let chunk = size.div_ceil(nthreads);

    let mut tables: Vec<(Table, Vec<u8>)> = Vec::new();
    thread::scope(|s| {
        let mut hs = Vec::new();
        for t in 0..nthreads {
            let start = t * chunk;
            let end = (start + chunk).min(size);
            let p = &path;
            hs.push(s.spawn(move || worker(p, start, end)));
        }
        for h in hs {
            tables.push(h.join().expect("worker panicked"));
        }
    });

    // merge worker tables into the first one
    let (mut t0, mut a0) = tables.swap_remove(0);
    for (t, a) in tables {
        merge(&mut t0, &mut a0, &t, &a);
    }

    // sort occupied slots by station name bytes
    let mut order: Vec<usize> =
        (0..t0.slots.len()).filter(|&i| t0.slots[i].len != 0).collect();
    {
        let slots = &t0.slots;
        let arena = &a0;
        order.sort_unstable_by(|&x, &y| {
            let ex = &slots[x];
            let ey = &slots[y];
            let nx = &arena[ex.off as usize..ex.off as usize + ex.len as usize];
            let ny = &arena[ey.off as usize..ey.off as usize + ey.len as usize];
            nx.cmp(ny)
        });
    }

    let mut out = Vec::with_capacity(order.len() * 32);
    for &i in &order {
        let e = &t0.slots[i];
        out.extend_from_slice(&a0[e.off as usize..e.off as usize + e.len as usize]);
        out.push(b'=');
        push_tenths(&mut out, e.min);
        out.push(b'/');
        push_cents(&mut out, e.sum, e.count as i64);
        out.push(b'/');
        push_tenths(&mut out, e.max);
        out.push(b'\n');
    }
    let so = std::io::stdout();
    let mut lk = so.lock();
    lk.write_all(&out).unwrap();
    lk.flush().unwrap();
}
