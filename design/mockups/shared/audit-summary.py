#!/usr/bin/env python3
"""Print a one-line-per-state summary of an audit.json written by shared/audit-runner.html."""
import json, sys
d = json.load(open(sys.argv[1]))
if "fatal" in d or "stuck" in d: print(d); sys.exit(1)
print("mock", d["mock"], "| script errors:", d["errors"])
bad = bool(d["errors"])
for r in d["results"]:
    f = r["contrastFailures"]
    print(f'{r["url"]:<46} frame {r["frame"]} controls {r["controls"]:>3} unnamed {len(r["unnamedControls"])} sem {r["semanticIds"]:>3} '
          f'minContrast {r["minContrast"]:<5} fails {len(f)} <11px {sum(len(v) for v in r["textBelow11px"].values())} '
          f'focusRules {r["focusVisibleRules"]} spill {len(r["spillPastFrame"])} hues {r["chromeHueBuckets30deg"]}')
    for k, v in f.items(): print("     contrast:", k, v[:4])
    for u in r["unnamedControls"][:4]: print("     unnamed:", u)
    for k, v in r["textBelow11px"].items(): print("     small:", k, v[:5])
    if r["spillPastFrame"]: print("     spill:", r["spillPastFrame"])
    bad = bad or bool(f) or bool(r["unnamedControls"]) or bool(r["spillPastFrame"]) or r["frame"] != [1600, 960] or not r["focusVisibleRules"]
for s in d.get("interaction", []): print("  step:", s)
sys.exit(1 if bad else 0)
