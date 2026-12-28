# blood-1brc

One Billion Rows benchmark, run for real: the same 1BRC task in three languages,
written by three AI agents in a head-to-head fight, then raced on a Raspberry Pi 5
and on AWS EC2 (x86 + Graviton) with every run byte-verified against ground truth.

Companion repo to the WLTechBlog video (link added at publish).

## The task

Same as the original 1BRC challenge: parse a text file of
`station;temperature` rows (temperature in tenths of a degree, e.g. `-12.3`),
compute min/mean/max per station, print stations sorted with a fixed format.
The dataset here is generated deterministically (splitmix64, fixed seed, 512
stations including UTF-8 names), so every tier below used provably the same
data. Ground truth is computed by an independent implementation
(`tools/verify_reference.py`), and **every timed run's output was byte-matched
against it** - a run that prints one wrong byte does not count.

## Toolchains (pinned, SHA-verified on every host)

| Language | Version | Build |
|---|---|---|
| Blood | v0.0.25 (pre-alpha, Dec 27 2026 release) | `blood build` (clang 19.1 backend) |
| Go | 1.27.5 | `go build` |
| Rust | 1.101.0 (rustup minimal) | `rustc -O -C panic=abort -C target-cpu=native` |

## Results

### Pi 5 (4x Cortex-A76, 8GB) - compute-bound tiers, median of 5 hot runs

| 10M rows (173MB) | wall | | 100M rows (1.74GB) | wall | RSS |
|---|---|---|---|---|---|
| **Blood** | **0.153s** | | **Blood** | **1.470s** | 1655MB |
| Go | 0.186s | | Go | 1.707s | 1657MB |
| Rust | 0.219s | | Rust | 1.910s | 182MB |

Round 2 optimize pass on the same task: Blood 0.522 -> 0.153 (3.4x),
Go ~0.30 -> 0.186, Rust 0.834 -> 0.219 (3.7x). All three agents independently
converged on the same architecture: per-core sharding, private hash tables,
merge in main.

### EC2 - 1 billion rows (17.36GB), 3 cold runs each after 2 warmups

Page cache dropped before every run. Mean of 3:

| | x86 (c7i.2xlarge, Xeon 8488C) | arm64 (c7g.2xlarge, Neoverse V1) | max RSS |
|---|---|---|---|
| Go | 131.73s | 132.05s | ~15.5GB |
| Rust | 132.04s | 131.66s | ~35MB |
| Blood | 131.83s | 131.68s | ~15.5GB |

Total spread across all 18 timed runs on two CPU architectures:
**0.84 seconds**. The winner ordering flips between chips. That is not a
language result - that is an I/O floor: gp3 baseline 125MB/s means the 17.36GB
input alone takes ~139s to read, and all three programs spend ~98% of their
wall time inside that read. The 100M RAM-resident tier above proves the
separation is real when the bottleneck moves back to compute.

### Build times (the compile tax, measured per host)

| | Pi 5 (R1 first build) | x86 | arm64 |
|---|---|---|---|
| Go | 6.07s | 2.88s | 2.84s |
| Rust | 0.08s | 0.31s | 0.43s |
| Blood | ~2.0s | 1.29s | 2.98s |

During round 1, Blood's failed check+build cycles cost 0.13-0.5s each while Go
burned a 6s compile per iteration. Final binary sizes: Blood 564KB,
Go 2.5MB, Rust 4.7MB.

### The dev fight (round 1, 10M rows, AI agents with identical prompts)

| Agent | Time to first verified pass | Steps | Failed builds |
|---|---|---|---|
| Go | 5m39s | 3 | 0 |
| Rust | 8m26s | 3 | 0 |
| Blood | 9m56s | 24 | 16 |

Rust hit zero borrow-checker errors the entire experiment (the folklore did
not survive contact with a real agent). Blood fought its own 18-day-old API
(the toolchain is too new for training data) but had the cheapest failure
loops by far. Full per-step logs are in the video.

## Repo layout

```
go/        Go implementation (main.go = raced R2; main-round1.go = the R1 survivor)
rust/      Rust implementation (single file, std-only, raced R2)
blood/     Blood implementation (main.blood R2 + main-round1.blood R1 + package.blood)
tools/     dataset generator, independent GT verifier, output checker, bench harness
results/   machine-readable summaries from every tier (bench-summary-*.json)
ec2-runner/ the full race-day harness used on EC2 (runner + stage scripts)
```

## Reproducing

Pi tier (10M or 100M rows, hot-cache):

```
python3 tools/gen_dataset.py 10000000 measurements.txt gt.txt
python3 tools/verify_reference.py measurements.txt gt.txt
# build each language per the table above, then:
python3 tools/check_output.py <program-output> gt.txt   # byte-match gate
python3 tools/bench100m.py                               # interleaved rounds + RSS + thermals
```

EC2 tier: `ec2-runner/race-day-runner-v7.sh` launches a Debian 13 instance,
stages the pinned toolchains (SHA-verified), generates the 1B dataset
on-instance (prefix-SHA-checked against the Pi dataset), builds all three
binaries on the instance (`-C target-cpu=native` makes on-host builds a
fairness requirement, not a convenience), runs 2 warmup + 3 cold timed runs
per binary with a byte-match gate on every run, and writes
`results/bench-summary.json`. The instance terminates itself when done.

## Honest caveats

- Blood v0.0.25 is an 18-day-old pre-alpha; its API changed between releases
  during the experiment and will keep changing. These numbers are a snapshot,
  not a verdict on where the language lands.
- Rust was compiled from a single file with `rustc` directly (no cargo, no
  crates.io), so the classic "Rust dependency compile tax" is not represented.
- The 1B dead heat is specific to storage: swap in a fast local NVMe or a
  RAM-resident file and the compute tiers' ordering is what you get.

## Hardware

- Pi 5: 4x Cortex-A76 @ 2.4GHz, 8GB, Debian 13, SD storage, 63-69C, zero
  throttling during all timed runs
- EC2 x86: c7i.2xlarge (Xeon 8488C, 8 vCPU, 16GB), Debian 13, gp3 EBS
- EC2 arm64: c7g.2xlarge (Graviton V1, 8 vCPU, 16GB), Debian 13, gp3 EBS
