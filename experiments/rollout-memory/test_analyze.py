"""analyze.py on a synthetic run (offline, ci/validate.sh)."""
import json
import os
import tempfile
import unittest

import analyze

MIB = 2**20
UID = "11111111-2222-3333-4444-555555555555"


def pod(name, mem, ready=True, deleting=False):
    return {"name": name, "uid": name + "-uid", "node": "n", "rs": "x", "phase": "Running", "deleting": deleting,
            "ready": ready, "running": True, "restarts": 0, "mem": mem}


class Synthetic(unittest.TestCase):
    def write(self, d, name, body):
        with open(os.path.join(d, name), "w") as f:
            f.write(body)

    def test_four_copies_oom_and_errors(self):
        with tempfile.TemporaryDirectory() as d:
            full, half = 2048 * MIB, 512 * MIB
            s = [{"t": 100 + i, "vm": 9 * 2**30, "events": {}, "pods": [pod("a", full), pod("b", full)]} for i in range(5)]
            s += [{"t": 105 + i, "vm": 10 * 2**30, "events": {}, "pods": [pod("a", full, False, True), pod("b", full),
                   pod("c", full), pod("d", full if i > 1 else half, False)]} for i in range(40)]
            self.write(d, "samples.jsonl", "\n".join(json.dumps(x) for x in s))
            self.write(d, "rollout-start", "101")
            self.write(d, "rollout-end", "150")
            self.write(d, "arm", "A")
            self.write(d, "params.env", "TWIN_MIB=2048\nPOST_S=10\n")
            self.write(d, "vm-memory.events", "low 0\nhigh 0\nmax 9\noom 2\noom_kill 2\n")
            path = f"/kindvm/abc/kubelet.slice/kubelet-kubepods-burstable-pod{UID.replace('-', '_')}.slice/cri-x.scope"
            self.write(d, "kernel.txt", f"x oom-kill:constraint=CONSTRAINT_MEMCG,nodemask=(null),oom_memcg=/kindvm,task_memcg={path},task=coredns,pid=7,uid=0\n")
            self.write(d, "pods.json", json.dumps({"items": [{"metadata": {"uid": UID, "namespace": "kube-system", "name": "coredns-1", "labels": {}}, "spec": {}}]}))
            self.write(d, "driver.jsonl", "\n".join(json.dumps({"t": 110 + i, "ok": i % 4 != 0, "err": None if i % 4 else "dns", "s": 0.2}) for i in range(20)))
            r = analyze.run_metrics(d)
            self.assertEqual((r["copies_max"], r["full_max"]), (4, 4))
            self.assertGreaterEqual(r["full4_s"], 30)
            self.assertEqual(r["ready_min"], 2)
            self.assertEqual(r["oom_kills"], 2)
            self.assertEqual(r["victims"][0]["pod"], "kube-system/coredns-1")
            self.assertIs(r["first_victim_model"], False)
            self.assertEqual(r["errors_by_kind"], {"dns": 5})
            h, _ = analyze.verdicts([r])
            self.assertTrue(h["H2"])
            self.assertFalse(h["H4"])


if __name__ == "__main__":
    unittest.main()
