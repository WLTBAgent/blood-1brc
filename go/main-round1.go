// One Billion Row Challenge - Go.
//
// Usage: go-1brc <input-file>
//
// Parallel map-reduce over file ranges: the input is split into one range
// per CPU, each interior range boundary aligned to the start of a line.
// Workers stream their range in fixed 4 MiB windows (memory stays flat for
// any file size), parse "station;temperature" lines, and fold into
// per-worker maps keyed by station name. Temperatures are integer tenths
// of a degree. The mean is sum*10/count in hundredths with round-half-
// away-from-zero (Decimal ROUND_HALF_UP semantics); min/max are exact
// tenths. Maps merge, names sort in byte order, one "name=min/mean/max"
// line per station on stdout.

package main

import (
	"bufio"
	"bytes"
	"fmt"
	"os"
	"runtime"
	"sort"
	"strconv"
	"sync"
)

const windowSize = 1 << 22 // 4 MiB streaming window per worker

type stat struct {
	min, max   int32 // tenths of a degree
	sum        int64 // tenths, running total
	count      int64
	minNegZero bool // source literal was "-0.0" and value is 0
	maxNegZero bool
}

func main() {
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

	workers := runtime.NumCPU()
	if workers > 16 {
		workers = 16
	}
	if size < 1<<20 {
		workers = 1
	}

	// Split the file into per-worker ranges aligned to line boundaries.
	bounds := make([]int64, workers+1)
	for i := 0; i <= workers; i++ {
		bounds[i] = size * int64(i) / int64(workers)
	}
	probe := make([]byte, 1024)
	for i := 1; i < workers; i++ {
		p := bounds[i]
		for p < size {
			n, err := f.ReadAt(probe, p)
			if k := bytes.IndexByte(probe[:n], '\n'); k >= 0 {
				p += int64(k) + 1
				break
			}
			if err != nil || n == 0 {
				p = size
				break
			}
			p += int64(n)
		}
		if p > size {
			p = size
		}
		bounds[i] = p
	}

	results := make([]map[string]*stat, workers)
	var wg sync.WaitGroup
	for w := 0; w < workers; w++ {
		wg.Add(1)
		go func(w int) {
			defer wg.Done()
			results[w] = scanRange(f, bounds[w], bounds[w+1])
		}(w)
	}
	wg.Wait()

	// Merge per-worker maps. Ties on equal values keep the first
	// occurrence, matching Python min()/max() semantics.
	global := make(map[string]*stat, 4096)
	for _, m := range results {
		for name, v := range m {
			g := global[name]
			if g == nil {
				global[name] = v
				continue
			}
			if v.min < g.min {
				g.min, g.minNegZero = v.min, v.minNegZero
			}
			if v.max > g.max {
				g.max, g.maxNegZero = v.max, v.maxNegZero
			}
			g.sum += v.sum
			g.count += v.count
		}
	}

	names := make([]string, 0, len(global))
	for name := range global {
		names = append(names, name)
	}
	sort.Strings(names) // Go string compare is byte order

	out := bufio.NewWriterSize(os.Stdout, 1<<20)
	var line []byte
	for _, name := range names {
		s := global[name]
		line = line[:0]
		line = append(line, name...)
		line = append(line, '=')
		if s.min == 0 && s.minNegZero {
			line = append(line, "-0.0"...)
		} else {
			line = appendDecimal(line, s.min, 10)
		}
		line = append(line, '/')
		mean := meanHundredths(s.sum, s.count)
		if mean == 0 && s.sum < 0 {
			line = append(line, "-0.00"...)
		} else {
			line = appendDecimal(line, mean, 100)
		}
		line = append(line, '/')
		if s.max == 0 && s.maxNegZero {
			line = append(line, "-0.0"...)
		} else {
			line = appendDecimal(line, s.max, 10)
		}
		line = append(line, '\n')
		out.Write(line)
	}
	if err := out.Flush(); err != nil {
		fatal(err)
	}
}

// scanRange aggregates every complete line whose start lies in [start, end),
// streaming in fixed-size windows so memory does not scale with file size.
func scanRange(f *os.File, start, end int64) map[string]*stat {
	m := make(map[string]*stat, 1024)
	if start >= end {
		return m
	}
	buf := make([]byte, windowSize)
	fill := 0 // valid bytes at the front of buf (a partial trailing line)
	pos := start
	for pos < end {
		if fill == len(buf) { // pathological: single line larger than window
			grown := make([]byte, len(buf)*2)
			copy(grown, buf[:fill])
			buf = grown
		}
		want := len(buf) - fill
		if left := end - pos; int64(want) > left {
			want = int(left)
		}
		n, err := f.ReadAt(buf[fill:fill+want], pos)
		pos += int64(n)
		valid := fill + n
		consumed := 0
		for {
			rel := bytes.IndexByte(buf[consumed:valid], '\n')
			if rel < 0 {
				break
			}
			processLine(buf[consumed:consumed+rel], m)
			consumed += rel + 1
		}
		rem := valid - consumed
		if rem > 0 {
			copy(buf, buf[consumed:valid])
		}
		fill = rem
		if err != nil {
			break
		}
	}
	if fill > 0 && pos >= end { // final line without trailing newline
		processLine(buf[:fill], m)
	}
	return m
}

func processLine(line []byte, m map[string]*stat) {
	si := bytes.IndexByte(line, ';')
	if si <= 0 || si == len(line)-1 {
		return
	}
	t, neg := parseTemp(line[si+1:])
	if s, ok := m[string(line[:si])]; ok {
		if t < s.min {
			s.min, s.minNegZero = t, neg
		}
		if t > s.max {
			s.max, s.maxNegZero = t, neg
		}
		s.sum += int64(t)
		s.count++
	} else {
		m[string(line[:si])] = &stat{min: t, max: t, sum: int64(t), count: 1, minNegZero: neg, maxNegZero: neg}
	}
}

// parseTemp converts a decimal literal with one fractional digit into
// integer tenths; neg reports the literal's sign even for "-0.0".
func parseTemp(b []byte) (t int32, neg bool) {
	i := 0
	if i < len(b) && (b[i] == '-' || b[i] == '+') {
		neg = b[i] == '-'
		i++
	}
	var ip, fr int32
	for i < len(b) && b[i] >= '0' && b[i] <= '9' {
		ip = ip*10 + int32(b[i]-'0')
		i++
	}
	if i < len(b) && b[i] == '.' {
		i++
		if i < len(b) && b[i] >= '0' && b[i] <= '9' {
			fr = int32(b[i] - '0')
		}
	}
	t = ip*10 + fr
	if neg {
		t = -t
	}
	return t, neg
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
		dst = strconv.AppendInt(dst, int64(ip), 10)
	} else {
		dst = append(dst, byte('0'+ip))
	}
	dst = append(dst, '.')
	for d := div / 10; d > 0; d /= 10 {
		dst = append(dst, byte('0'+(fr/d)%10))
	}
	return dst
}

func fatal(err error) {
	fmt.Fprintln(os.Stderr, "go-1brc:", err)
	os.Exit(1)
}
