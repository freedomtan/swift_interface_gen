#!/usr/bin/env python3
"""Render public_fw_results.json as a Markdown table for GitHub Actions'
$GITHUB_STEP_SUMMARY, so pass/fail/coverage trends are visible from the
workflow run page without downloading the JSON artifact."""
import json
import sys

def main():
    path = sys.argv[1] if len(sys.argv) > 1 else "public_fw_results.json"
    with open(path) as f:
        results = json.load(f)
    results.sort(key=lambda r: r["framework"])

    passed = sum(1 for r in results if r["final_missing"] == 0 and not r["error"])
    errors = sum(1 for r in results if r["error"])
    missing = sum(1 for r in results if r["final_missing"] != 0 and not r["error"])

    print(f"### Public framework suite: {passed}/{len(results)} PASS "
          f"({missing} with missing symbols, {errors} errors)\n")
    total_shims = sum(r.get("silgen_shims", -1) for r in results if r.get("silgen_shims", -1) >= 0)
    if any(r.get("silgen_shims", -1) >= 0 for r in results):
        print(f"Total `@_silgen_name` shims: {total_shims}\n")
    print("| Framework | TBD syms | 1st-pass | shims | final | type% | member% | status |")
    print("|---|---:|---:|---:|---:|---:|---:|---|")
    for r in results:
        status = "ERROR" if r["error"] else ("PASS" if r["final_missing"] == 0 else "MISS")
        fp = r["first_pass_stubs"]
        sh = r.get("silgen_shims", -1)
        fin = r["final_missing"]
        tc = r["type_coverage"]
        mc = r["member_coverage"]
        fp_str = str(fp) if fp >= 0 else "?"
        sh_str = str(sh) if sh >= 0 else "?"
        fin_str = str(fin) if fin >= 0 else "?"
        tc_str = f"{tc}%" if tc >= 0 else "?"
        mc_str = f"{mc}%" if mc >= 0 else "?"
        marker = {"PASS": "✅", "MISS": "⚠️", "ERROR": "❌"}[status]
        print(f"| {r['framework']} | {r['tbd_symbols']} | {fp_str} | {sh_str} | {fin_str} | "
              f"{tc_str} | {mc_str} | {marker} {status} |")

if __name__ == "__main__":
    main()
