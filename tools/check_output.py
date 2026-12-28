#!/usr/bin/env python3
# check_output.py — protocol §5 checker: candidate stdout must byte-match GT.
# Usage: check_output.py GTFILE CANDIDATE_FILE
import sys

def main():
    gt = open(sys.argv[1], "rb").read()
    cand = open(sys.argv[2], "rb").read()
    if gt == cand:
        print("CHECK-PASS")
        return
    gl, cl = gt.splitlines(), cand.splitlines()
    print(f"CHECK-FAIL: gt_lines={len(gl)} cand_lines={len(cl)}")
    shown = 0
    for i in range(min(len(gl), len(cl))):
        if gl[i] != cl[i]:
            print(f"first diff line {i}:")
            print(f"  expected: {gl[i][:120]!r}")
            print(f"  got:      {cl[i][:120]!r}")
            shown += 1
            if shown >= 3:
                break
    if shown == 0:
        print("common prefix matches; length or tail differs")
    sys.exit(1)

if __name__ == "__main__":
    main()
