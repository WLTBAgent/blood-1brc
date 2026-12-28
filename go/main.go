// One Billion Row Challenge - Go, tuned build.
//
// Usage: go-1brc <input-file>
//
// The input is memory-mapped (syscall.Mmap) and split into one line-aligned
// range per CPU. Each worker scans its range in place - no buffers, no
// copies - parses temperatures backward from the line end into integer
// tenths of a degree, and folds lines into a custom open-addressing table:
// linear probing, hash + stats stored inline in a flat slice, names
// interned in a byte arena. No Go pointers sit in the hot structures, so
// the collector has nothing to trace (and is switched off for the run).
// Lines fold in file order per worker; tables merge in worker order, which
// is also file order across the sharded ranges, so the first occurrence of
// a value wins ties - Python min()/max() first-minimal semantics,
// observable only in the "-0.0" vs "0.0" display case. The mean is
// sum*10/count in hundredths rounded half away from zero (Decimal
// ROUND_HALF_UP); min/max are exact tenths. Names sort in byte order and
// the report goes out as one buffered write.

package main

import (
	"bytes"
	"fmt"
	"os"
	"runtime"
	"runtime/debug"
	"sort"
	"sync"
	"syscall"
)

// slot is one open-addressing bucket. hash==0 marks the slot empty (real
// hashes are forced nonzero). Everything is value-typed: a []slot carries
// no pointers for the GC to trace.
type slot struct {
	hash  uint64
	sum   int64 // tenths, running total
	count int64
	off   int32 // name offset into the owning table's arena
	nlen  int32 // name length (<= 100 per spec)
	min   int32 // tenths
	max   int32 // tenths
	minNZ bool  // stored min is 0 and its source literal was negative
	maxNZ bool  // stored max is 0 and its source literal was negative
}

type table struct {
	slots []slot
	mask  int // len(slots)-1; int is 64-bit on every target platform here
	used  int
	arena []byte
}

func newTable(size int) *table {
	return &table{
		slots: make([]slot, size),
		mask:  size - 1,
		arena: make([]byte, 0, 1<<16),
	}
}

func (t *table) grow() {
	n := len(t.slots) * 2
	ns := make([]slot, n)
	m := n - 1
	for i := range t.slots {
		s := t.slots[i]
		if s.hash == 0 {
			continue
		}
		j := int(s.hash) & m
		for ns[j].hash != 0 {
			j = (j + 1) & m
		}
		ns[j] = s
	}
	t.slots = ns
	t.mask = m
}

// find returns the slot index for (name, hash), inserting an empty entry
// when absent. Name bytes are interned into the arena on insert.
func (t *table) find(name []byte, h uint64) int {
	if (t.used+1)*8 > len(t.slots)*7 {
		t.grow()
	}
	idx := int(h) & t.mask
	for {
		s := &t.slots[idx]
		if s.hash == 0 {
			off := len(t.arena)
			t.arena = append(t.arena, name...)
			s.hash = h
			s.off = int32(off)
			s.nlen = int32(len(name))
			t.used++
			return idx
		}
		if s.hash == h && s.nlen == int32(len(name)) &&
			bytes.Equal(t.arena[s.off:s.off+s.nlen], name) {
			return idx
		}
		idx = (idx + 1) & t.mask
	}
}

// scan aggregates every complete line whose start lies in [start, end),
// reading straight out of the mapping.
func (t *table) scan(data []byte, start, end int64) {
	seg := data[start:end]
	for {
		nl := bytes.IndexByte(seg, '\n')
		if nl < 0 {
			break
		}
		t.line(seg[:nl])
		seg = seg[nl+1:]
	}
	if len(seg) > 0 { // final line without trailing newline
		t.line(seg)
	}
}

// line folds one measurement line. The temperature is parsed backward from
// the end (format "station;-d.d" or "station;dd.d"), which avoids a second
// forward scan per line. Anything that does not match the expected shape
// falls back to the forward parser; malformed lines are skipped, as before.
func (t *table) line(l []byte) {
	n := len(l)
	if n < 5 { // shortest valid line is "a;0.0"
		return
	}
	if l[n-2] != '.' {
		t.lineSlow(l)
		return
	}
	v := int32(l[n-1] - '0') // tenths digit
	j := n - 3
	if l[j] < '0' || l[j] > '9' {
		t.lineSlow(l)
		return
	}
	p := int32(10)
	for j >= 0 && l[j] >= '0' && l[j] <= '9' {
		v += int32(l[j]-'0') * p
		p *= 10
		j--
	}
	neg := false
	if j >= 0 && (l[j] == '-' || l[j] == '+') {
		neg = l[j] == '-'
		j--
	}
	if j < 0 || l[j] != ';' || p > 1000 {
		t.lineSlow(l)
		return
	}
	if neg {
		v = -v
	}
	t.fold(l[:j], v, neg)
}

// lineSlow is the forward parser used when the fast backward walk does not
// recognize the line shape.
func (t *table) lineSlow(l []byte) {
	si := bytes.IndexByte(l, ';')
	if si <= 0 || si == len(l)-1 {
		return
	}
	tp := l[si+1:]
	if len(tp) < 3 || tp[len(tp)-2] != '.' {
		return
	}
	i := 0
	neg := false
	if c := tp[0]; c == '-' || c == '+' {
		neg = c == '-'
		i = 1
	}
	dot := len(tp) - 2
	v := int32(tp[dot+1] - '0')
	p := int32(1)
	for j := dot - 1; j >= i; j-- {
		v += int32(tp[j]-'0') * p
		p *= 10
	}
	if neg {
		v = -v
	}
	t.fold(l[:si], v, neg)
}

// fold updates the table with one parsed value.
func (t *table) fold(name []byte, v int32, neg bool) {
	h := fnvHash(name)
	idx := t.find(name, h)
	s := &t.slots[idx]
	if s.count == 0 {
		s.min, s.max = v, v
		s.minNZ, s.maxNZ = neg, neg
		s.sum = int64(v)
		s.count = 1
		return
	}
	if v < s.min {
		s.min, s.minNZ = v, neg
	}
	if v > s.max {
		s.max, s.maxNZ = v, neg
	}
	s.sum += int64(v)
	s.count++
}

const (
	fnvOff  = 14695981039346656037
	fnvPrim = 1099511628211
)

func fnvHash(b []byte) uint64 {
	h := uint64(fnvOff)
	for i := 0; i < len(b); i++ {
		h ^= uint64(b[i])
		h *= fnvPrim
	}
	if h == 0 {
		h = 1 // zero is the empty-slot sentinel
	}
	return h
}

// meanHundredths returns sum*10/count (hundredths of a degree) rounded
// half away from zero, matching Decimal ROUND_HALF_UP.
func meanHundredths(sum, count int64) int32 {
	num := sum * 10
	den := count
	if num >= 0 {
		return int32((2*num + den) / (2 * den))
	}
	return -int32((2*(-num) + den) / (2 * den))
}

// appendDecimal appends v/div as a decimal with exactly as many fractional
// digits as div has zeros (10 -> "d.d", 100 -> "d.dd").
func appendDecimal(dst []byte, v int32, div int32) []byte {
	if v < 0 {
		dst = append(dst, '-')
		v = -v
	}
	ip := v / div
	fr := v % div
	if ip >= 10 {
		dst = append(dst, byte('0'+ip/10))
		dst = append(dst, byte('0'+ip%10))
	} else {
		dst = append(dst, byte('0'+ip))
	}
	dst = append(dst, '.')
	for d := div / 10; d > 0; d /= 10 {
		dst = append(dst, byte('0'+(fr/d)%10))
	}
	return dst
}

func main() {
	debug.SetGCPercent(-1) // hot structures hold no pointers
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: go-1brc <input-file>")
		os.Exit(2)
	}
	f, err := os.Open(os.Args[1])
	if err != nil {
		fatal(err)
	}
	defer f.Close()
	fi, err := f.Stat()
	if err != nil {
		fatal(err)
	}
	size := fi.Size()
	if size == 0 {
		return
	}
	data, err := syscall.Mmap(int(f.Fd()), 0, int(size), syscall.PROT_READ, syscall.MAP_PRIVATE)
	if err != nil {
		fatal(err)
	}
	syscall.Madvise(data, syscall.MADV_SEQUENTIAL)

	workers := runtime.NumCPU()
	bounds := make([]int64, workers+1)
	for i := 0; i <= workers; i++ {
		bounds[i] = size * int64(i) / int64(workers)
	}
	for i := 1; i < workers; i++ {
		p := bounds[i]
		if k := bytes.IndexByte(data[p:], '\n'); k >= 0 {
			bounds[i] = p + int64(k) + 1
		} else {
			bounds[i] = size
		}
	}

	tables := make([]*table, workers)
	var wg sync.WaitGroup
	for w := 0; w < workers; w++ {
		wg.Add(1)
		go func(w int) {
			defer wg.Done()
			t := newTable(1 << 10)
			t.scan(data, bounds[w], bounds[w+1])
			tables[w] = t
		}(w)
	}
	wg.Wait()

	// Merge in worker order = file order across ranges: on value ties the
	// earlier occurrence wins, matching Python min()/max().
	g := newTable(1 << 10)
	for _, t := range tables {
		for i := range t.slots {
			s := &t.slots[i]
			if s.hash == 0 {
				continue
			}
			idx := g.find(t.arena[s.off:s.off+s.nlen], s.hash)
			gs := &g.slots[idx]
			if gs.count == 0 {
				gs.min, gs.max = s.min, s.max
				gs.minNZ, gs.maxNZ = s.minNZ, s.maxNZ
				gs.sum, gs.count = s.sum, s.count
				continue
			}
			if s.min < gs.min {
				gs.min, gs.minNZ = s.min, s.minNZ
			}
			if s.max > gs.max {
				gs.max, gs.maxNZ = s.max, s.maxNZ
			}
			gs.sum += s.sum
			gs.count += s.count
		}
	}

	type row struct {
		name []byte
		s    *slot
	}
	rows := make([]row, 0, g.used)
	for i := range g.slots {
		s := &g.slots[i]
		if s.hash != 0 {
			rows = append(rows, row{g.arena[s.off : s.off+s.nlen], s})
		}
	}
	sort.Slice(rows, func(a, b int) bool { return bytes.Compare(rows[a].name, rows[b].name) < 0 })

	out := make([]byte, 0, len(rows)*48+64)
	for _, r := range rows {
		s := r.s
		out = append(out, r.name...)
		out = append(out, '=')
		if s.min == 0 && s.minNZ {
			out = append(out, "-0.0"...)
		} else {
			out = appendDecimal(out, s.min, 10)
		}
		out = append(out, '/')
		mean := meanHundredths(s.sum, s.count)
		if mean == 0 && s.sum < 0 {
			out = append(out, "-0.00"...)
		} else {
			out = appendDecimal(out, mean, 100)
		}
		out = append(out, '/')
		if s.max == 0 && s.maxNZ {
			out = append(out, "-0.0"...)
		} else {
			out = appendDecimal(out, s.max, 10)
		}
		out = append(out, '\n')
	}
	if _, err := os.Stdout.Write(out); err != nil {
		fatal(err)
	}
}

func fatal(err error) {
	fmt.Fprintln(os.Stderr, "go-1brc:", err)
	os.Exit(1)
}
