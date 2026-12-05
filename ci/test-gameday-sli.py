"""Unit test of scripts/gameday-sli.py on ci/fixtures/gameday/probe.log:
8 requests in the old format, 2 failed (no answer, 503), 1 slow (19.2 s), 1
non-JSON line; then 2 in the format with the retry: one answered on its retry
after a refused first try, one on the first try. Then
ci/fixtures/gameday/probe-2pods.log, two probe pods (live A-030, F3): a
warm-up line per new pod, the pod of each request, and a 33 s time with no
line from any pod (pod a evicted, pod c not yet probing).
Usage: python3 -I ci/test-gameday-sli.py"""
import importlib.util, math, pathlib, sys
sys.dont_write_bytecode = True  # no __pycache__ in the work tree
root = pathlib.Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("sli", root / "scripts/gameday-sli.py")
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
lines = open(root / "ci/fixtures/gameday/probe.log").read().splitlines()

r = m.sli(lines)
assert (r["requests"], r["failed"], r["slow_or_failed"], r["skipped_lines"]) == (10, 2, 3, 1), r
assert math.isclose(r["availability"], 8 / 10) and math.isclose(r["latency"], 7 / 10), r
# The retried request counts as answered for the user; the first try did not.
assert r["retried"] == 1 and math.isclose(r["first_try_availability"], 1 / 2), r
# 30 days at one probe every 2 s = 1,296,000 requests; 0.5 % = 6,480 may fail.
assert math.isclose(r["avail_budget_used_pct"], 100 * 2 / 6480), r
# 5 % = 64,800 may be slow or fail.
assert math.isclose(r["latency_budget_used_pct"], 100 * 3 / 64800), r
# Latency of the 8 answered requests, nearest rank: p50 the 4th, p95 the 8th.
assert (r["p50_s"], r["p95_s"]) == (3.8, 19.2), r
# The window keeps only lines inside [from, to].
w = m.sli(lines, "2026-11-20T20:00:08Z", "2026-11-20T20:00:14Z")
assert (w["requests"], w["failed"]) == (4, 1), w
# Old-format lines only: no first-try figure, not a made-up 100 %.
assert w["first_try_availability"] is None, w
# An empty window is an error, never a met objective.
try:
    m.sli(lines, "2026-11-21T00:00:00Z")
    raise AssertionError("empty window accepted")
except SystemExit as e:
    assert "no probe lines" in str(e)
# The old format has no pod, and its 6 s pause is not a gap at 15 s.
assert r["per_pod"] == {} and r["gaps"] == [] and r["warmups"] == [], r
two = open(root / "ci/fixtures/gameday/probe-2pods.log").read().splitlines()
t = m.sli(two)
# Warm-up lines are reported apart: not requests, not skipped lines.
assert (t["requests"], t["failed"], t["skipped_lines"]) == (6, 0, 0), t
assert t["per_pod"] == {"probe-a": 2, "probe-b": 3, "probe-c": 1}, t
assert [(p, w, n) for _, p, w, n in t["warmups"]] == [("probe-a", 0.0, 1), ("probe-c", 3.0, 3)], t
# The merged stream: 18:00:22 -> 18:00:55 is a 33 s measurement gap; the
# 7-8 s spacing between the two pods is not.
assert t["gaps"] == [("18:00:22", 33.0)], t
assert m.sli(two, gap=40)["gaps"] == [], "threshold not applied"
print("gameday-sli: 10 cases pass")
