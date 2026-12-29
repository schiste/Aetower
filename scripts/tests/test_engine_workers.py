"""Engine owns each worker from spawn through cancellation and shutdown."""
from pathlib import Path
import re
import unittest


ROOT = Path(__file__).resolve().parents[2] / "rust/crates/aetower-core/src"
ENGINE = (ROOT / "engine.rs").read_text().split("#[cfg(test)]\nmod tests", 1)[0]
SLOTS = ("worker", "adapter_worker", "telemetry_worker", "history_maintenance_worker",
         "system_marker_worker", "regression_worker")
ROLES = ("tick_worker", *SLOTS[1:])
SCHEDULED = tuple(slot for slot in SLOTS if slot != "system_marker_worker")


def method(source, name):
    match = re.search(rf"^    (?:pub(?:\(super\))? )?fn {name}\(.*?^    }}", source, re.S | re.M)
    if not match:
        raise AssertionError(f"missing engine method {name}")
    return re.sub(r"//[^\n]*", "", match.group())


def compact(body):
    return re.sub(r"\s+", "", body)


def check_coordinator(body):
    if re.search(r"\b(?:while|for|loop)\b|move\s*\|\|", body):
        raise AssertionError("worker loop belongs outside startup")
    if len(body.splitlines()) > 35:
        raise AssertionError("keep engine startup under 35 lines")


def check_installations(body):
    body = compact(body)
    pairs = re.findall(r"engine\.(\w+)=Some\(spawner\.spawn\(engine\.(\w+)\(\)\)\);", body)
    if pairs != list(zip(SLOTS, ROLES)) or body.count("spawn(") != len(SLOTS):
        raise AssertionError("spawn and install each engine role once in startup order")


def check_stop(body):
    body = compact(body)
    wake, found, drain = body.partition("worker.thread().unpark();")
    if (not found or ".join(" in wake or "stop_reputation_lookups(" in wake
            or tuple(re.findall(r"self\.(\w+)\.as_ref\(\)", wake)) != SCHEDULED):
        raise AssertionError("wake all scheduled workers before draining or joining")
    for action in ("running.store(false,", "history_maintenance_cancel.store(true,",
                   "system_marker_generation.fetch_add(1,"):
        if action not in wake:
            raise AssertionError(f"missing cancellation before wake: {action}")
    if not drain.startswith("}self.adapters.stop_reputation_lookups();"):
        raise AssertionError("drain reputation lookups before joining")
    if tuple(re.findall(r"self\.(\w+)\.take\(\)", drain)) != (*SCHEDULED, "system_marker_worker"):
        raise AssertionError("stop must take all handles")
    if ("self.system_marker_worker.take()&&worker.is_finished()" not in drain
            or drain.count("worker.join()") != len(SLOTS)):
        raise AssertionError("only a finished system marker can be joined")


class EngineWorkers(unittest.TestCase):
    def test_worker_lifetime(self):
        entry = method(ENGINE, "start")
        check_coordinator(entry)
        startup = method(ENGINE, "start_with")
        check_coordinator(startup)
        check_installations(entry + startup)
        self.assertIn("self.start_with(&mut ThreadSpawner)", entry)
        prepared, _, installed = compact(startup).partition("engine.worker=Some(")
        self.assertRegex(prepared, r"running\.swap\(true,.*start_reputation_lookups\(\).*"
                                   r"history_maintenance_cancel\.store\(false,")
        self.assertIn("startup.committed=true;", installed)
        self.assertEqual(tuple(re.findall(r"^    (\w+): Option<JoinHandle<\(\)>>,", ENGINE, re.M)), SLOTS)
        workers = (ROOT / "engine/workers.rs").read_text()
        self.assertNotRegex(workers, r"JoinHandle|(?:thread::|\.)spawn\(")
        for role in ROLES:
            worker = method(ENGINE if role == "tick_worker" else workers, role)
            self.assertIn("move ||", worker, role)
            self.assertNotRegex(worker, r"(?:thread::|\.)spawn\(", role)
        marker = method(workers, "system_marker_worker")
        self.assertRegex(compact(marker), r"system_marker_generation\.fetch_add\(1,.*"
                                           r"move\|\|.*ingest_recent_system_markers\(.*worker_generation,")
        check_stop(method(ENGINE, "stop"))

    def test_bad_startups(self):
        lines = [f"engine.{slot} = Some(spawner.spawn(engine.{role}()));"
                 for slot, role in zip(SLOTS, ROLES)]
        valid = "\n".join(lines)
        check_installations(valid)
        for body in (valid + lines[0], valid.replace(lines[2], ""), valid + "thread::spawn(extra);",
                     valid.replace("engine.tick_worker()", "engine.adapter_worker()")):
            with self.assertRaisesRegex(AssertionError, "each engine role once"):
                check_installations(body)
        with self.assertRaisesRegex(AssertionError, "loop"):
            check_coordinator("while running.load(ordering) {}")

    def test_join_before_wake(self):
        stop = method(ENGINE, "stop")
        with self.assertRaisesRegex(AssertionError, "wake all"):
            check_stop(stop.replace("worker.thread().unpark();", "worker.join(); worker.thread().unpark();"))
        with self.assertRaisesRegex(AssertionError, "finished system marker"):
            check_stop(stop.replace("&& worker.is_finished()", ""))
