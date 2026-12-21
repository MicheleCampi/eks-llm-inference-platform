"""Tests of analyze.py and export_prom.py on synthetic soak data, offline.
python3 -I -m unittest discover -s experiments/soak/report  (ci/validate.sh)"""
import csv
import gzip
import io
import json
import os
import sys
import tempfile
import unittest
import xml.dom.minidom

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import analyze  # noqa: E402
import export_prom  # noqa: E402

START = analyze.START
STEP = 600  # one scheduled request every 10 min: 1008 per week


def week_start(t):
    return analyze.week_start(t)


class Synthetic:
    """14 days, two workloads; C1-C11 each once; a few errors and slow
    requests placed where the assertions expect them."""

    def __init__(self, d):
        self.d = d
        os.makedirs(os.path.join(d, "data"))
        offs = list(range(0, 7 * 86400, STEP))
        with gzip.open(os.path.join(d, "schedule.csv.gz"), "wt") as f:
            f.write("offset,workload,ctx,gen\n")
            for i, o in enumerate(offs):
                f.write(f"{o},{'chat' if i % 2 else 'code'},100,10\n")
        self.inj = {f"C{k}": START + 86400 + (k - 1) * 18 * 3600 + 3 * 3600 for k in range(1, 12)}
        self.down = (START + 2 * 86400 + 600, START + 2 * 86400 + 3 * 3600)  # driver down ~2.8 h
        rows = []
        base = week_start(START)
        while base < START + 14 * 86400:
            for i, o in enumerate(offs):
                t = base + o
                if not (START <= t < START + 14 * 86400) or self.down[0] <= t < self.down[1]:
                    continue
                outcome, ttft = "good", 1.0 + (0.1 if t >= START + 7 * 86400 else 0)
                if self.inj["C6"] <= t < self.inj["C6"] + 3600:
                    outcome, ttft = "slow", 20.0
                if self.inj["C9"] <= t < self.inj["C9"] + 600:
                    outcome, ttft = "error", None
                if self.inj["C11"] <= t < self.inj["C11"] + 1800:
                    outcome, ttft = "slow", 15.0
                rows.append({"i": i, "c": 0, "w": "chat", "sent": t + 0.01, "late": 0.01, "ctx": 100, "gen": 10,
                             "status": 0 if outcome == "error" else 200, "ttft": ttft, "tpot": 0.2,
                             "n": 0 if outcome == "error" else 10, "o": outcome, "err": "x" if outcome == "error" else None})
            base += 7 * 86400
        by_day = {}
        for r in rows:
            by_day.setdefault(analyze.utc(r["sent"])[:10], []).append(r)
        for day, rs in by_day.items():
            with open(os.path.join(d, "data", f"requests-{day}.jsonl"), "w") as f:
                for r in rs:
                    f.write(json.dumps(r) + "\n")
        self.rows = rows
        with open(os.path.join(d, "chaos-log.jsonl"), "w") as f:
            for cid, t in self.inj.items():
                f.write(json.dumps({"id": cid, "step": "start", "start": t, "end": t + 5, "rc": 0}) + "\n")
                if cid in ("C2", "C6", "C11"):
                    dur = {"C2": 1800, "C6": 3600, "C11": 1800}[cid]
                    f.write(json.dumps({"id": cid, "step": "end", "start": t + dur, "end": t + dur + 5, "rc": 0}) + "\n")
        cal = {"start": START, "injections": [{"id": k, "at": v, "at_utc": analyze.utc(v)[:16] + "Z", "end_after_min": None}
                                               for k, v in self.inj.items()]}
        with open(os.path.join(d, "calendar.json"), "w") as f:
            json.dump(cal, f)
        with open(os.path.join(d, "incidents.csv"), "w", newline="") as f:
            w = csv.writer(f)
            w.writerow(["id", "alert", "slo", "paged_utc", "acked_utc", "mitigated_utc", "resolved_utc", "cause", "postmortem_merged_utc"])
            c6 = self.inj["C6"]
            w.writerow(["INC-001", "SoakSLOFastBurn", "latency", analyze.utc(c6 + 600), analyze.utc(c6 + 900),
                        analyze.utc(c6 + 3600), analyze.utc(c6 + 4000), "C6", analyze.utc(c6 + 86400)])
            c8 = self.inj["C8"]
            w.writerow(["INC-002", "SoakTelemetryAbsent", "", analyze.utc(c8 + 660), analyze.utc(c8 + 1500),
                        analyze.utc(c8 + 1200), analyze.utc(c8 + 1300), "C8", analyze.utc(c8 + 2 * 86400)])
        os.makedirs(os.path.join(d, "prom"))
        mem = [{"metric": {"pod": "qwen-a"}, "values": [[START + k * 3600, str(4e9 * (1 + 0.001 * k / 24))] for k in range(300)]}]
        with open(os.path.join(d, "prom", "vllm_working_set.json"), "w") as f:
            json.dump(mem, f)
        rst = [{"metric": {"namespace": "soak", "pod": "qwen-a", "container": "vllm"},
                "values": [[self.inj["C1"] + 1800, "1"], [START + 5 * 86400 + 4 * 3600, "1"]]}]
        with open(os.path.join(d, "prom", "restarts_1h.json"), "w") as f:
            json.dump(rst, f)

    def args(self, **kw):
        a = ["--data", os.path.join(self.d, "data"), "--chaos-log", os.path.join(self.d, "chaos-log.jsonl"),
             "--schedule", os.path.join(self.d, "schedule.csv.gz"), "--calendar", os.path.join(self.d, "calendar.json"),
             "--incidents", os.path.join(self.d, "incidents.csv"), "--prom", os.path.join(self.d, "prom"),
             "--reports", "1=2026-12-22T09:00:00Z,2=2026-12-30T09:00:00Z", "--out", os.path.join(self.d, "out")]
        for k, v in kw.items():
            a += [f"--{k}", str(v)]
        return a


class AnalyzeTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.s = Synthetic(cls.tmp.name)
        cls.R = analyze.main(cls.s.args())

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def test_totals_count_not_sent_as_errors(self):
        t = self.R["total"]
        self.assertEqual(t["requests"], 2016)
        missing = sum(1 for k in range(0, 14 * 86400, STEP) if self.s.down[0] <= START + k < self.s.down[1])
        self.assertEqual(t["not_sent"], missing)
        self.assertEqual(t["sent"], len(self.s.rows))
        self.assertEqual(t["errors"], missing + 1)  # C9's 10 minutes hold one request

    def test_down_hours_are_invalid(self):
        self.assertGreaterEqual(self.R["down_hours"], 2)
        self.assertEqual(self.R["driver_bound_hours"], 0)

    def test_h3_planned_changes(self):
        h3 = {r["id"]: r["ok"] for r in self.R["hypotheses"]["H3"]["rows"]}
        self.assertEqual(h3, {"C2": True, "C3": True, "C4": True, "C5": True, "C10": True})
        self.assertEqual(self.R["hypotheses"]["H3"]["verdict"], "holds")

    def test_h7_against_other_week(self):
        h7 = self.R["hypotheses"]["H7"]
        self.assertEqual(h7["not_good_window"], 3)
        self.assertEqual(h7["not_good_other_week"], 0)
        self.assertEqual(h7["verdict"], "refuted")

    def test_h4_drift_and_restarts(self):
        h4 = self.R["hypotheses"]["H4"]
        self.assertAlmostEqual(h4["ttft_drift"], 0.1, places=6)
        self.assertEqual(h4["restarts_without_injection"], 1)
        self.assertEqual(h4["verdict"], "refuted")
        self.assertLess(h4["memory"][0]["growth_pct_per_week"], 5)

    def test_h2_h6_from_incidents(self):
        h2 = self.R["hypotheses"]["H2"]
        self.assertEqual(h2["c6_page_after_min"], 10.0)
        self.assertEqual(h2["c8_page_after_min"], 11.0)
        self.assertEqual(self.R["hypotheses"]["H6"]["weekly_reports"][0]["due_utc"], "2026-12-22T23:59:59Z")
        self.assertFalse(self.R["hypotheses"]["H6"]["weekly_reports"][1]["ok"])  # due 29/12, merged 30/12
        self.assertEqual(self.R["hypotheses"]["H6"]["verdict"], "refuted")

    def test_calendar_seal_is_checked(self):
        self.assertFalse(self.R["calendar"]["matches_seal"])  # synthetic calendar, not the sealed one

    def test_outputs(self):
        out = os.path.join(self.tmp.name, "out")
        for f in ("soak-hourly-sli.svg", "soak-budget.svg", "soak-ttft-weeks.svg", "soak-cost-per-day.svg", "soak-vllm-memory.svg"):
            xml.dom.minidom.parse(os.path.join(out, f))
        with open(os.path.join(out, "tables.md")) as f:
            md = f.read()
        for h in ("| H1 |", "| H7 |", "### Injections", "does NOT match"):
            self.assertIn(h, md)
        with open(os.path.join(out, "results.json")) as f:
            json.load(f)

    def test_partial_run_does_not_judge_h1(self):
        R = analyze.main(self.s.args(until=START + 7 * 86400, out=os.path.join(self.tmp.name, "w1")))
        self.assertFalse(R["complete"])
        self.assertTrue(R["hypotheses"]["H1"]["verdict"].startswith("not judged"))
        self.assertEqual(R["total"]["requests"], 1008)
        self.assertEqual(R["budget_requests"]["requests_14d"], 2016)  # from the schedule, not week 1 alone


class ExportTest(unittest.TestCase):
    def test_chunks_by_day_and_merges(self):
        calls = []

        class Resp(io.BytesIO):
            def __enter__(self):
                return self

            def __exit__(self, *a):
                return False

        def opener(req, timeout):
            calls.append(req.full_url)
            q = dict(p.split("=", 1) for p in req.full_url.split("?", 1)[1].split("&"))
            t0 = float(q["start"])
            return Resp(json.dumps({"status": "success", "data": {"result": [
                {"metric": {"pod": "qwen-a"}, "values": [[t0, "1"], [t0 + 300, "2"]]}]}}).encode())

        with tempfile.TemporaryDirectory() as d:
            os.environ.update(GC_PROM_URL="https://example.invalid/api/prom", GC_PROM_USER="1", GC_PROM_READ_TOKEN="t")
            args = ["--from", "2026-12-11T22:00:00Z", "--to", "2026-12-13T22:00:00Z", "--out", d, "--only", "vllm_working_set"]
            export_prom.main(args, opener=opener)
            export_prom.main(args, opener=opener)  # second run merges, no duplicates
            with open(os.path.join(d, "vllm_working_set.json")) as f:
                res = json.load(f)
        self.assertEqual(len(calls), 4)
        self.assertTrue(all(c.startswith("https://example.invalid/api/prom/api/v1/query_range?") for c in calls))
        self.assertEqual(len(res), 1)
        self.assertEqual(len(res[0]["values"]), 4)


if __name__ == "__main__":
    unittest.main()
