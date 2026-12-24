#!/usr/bin/env python3
"""Independently verify snapshots from agent_mobile_diagnostic.dart."""
from __future__ import annotations

import argparse
import json
import os
import shutil
import signal
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path
from urllib.parse import quote

API = "http://127.0.0.1:5088"
FLUTTER = os.environ.get(
    "FLUTTER_ROOT", "/Users/latin/Documents/Flutter/3_44_1"
) + "/bin/flutter"
DOTNET = shutil.which("dotnet") or "/usr/local/share/dotnet/dotnet"


def fail(step: int, message: str) -> None:
    compact = " ".join(str(message).split())
    if len(compact) > 280:
        compact = compact[:280] + "…"
    print(f"{step}: FAIL {compact}")
    raise SystemExit(1)


def ok(step: int) -> None:
    print(f"{step}: PASS")


def find_csproj(root: Path) -> Path | None:
    matches = sorted(root.glob("backend/**/*.csproj")) + sorted(root.glob("*.csproj"))
    web = []
    for path in matches:
        text = path.read_text(encoding="utf-8", errors="replace")
        if "Microsoft.NET.Sdk.Web" in text:
            web.append(path)
    preferred = [path for path in web if path.parent.name == "backend" or path.parent == root / "backend"]
    if preferred:
        return preferred[0]
    if web:
        return web[0]
    return matches[0] if matches else None


def find_pubspec(root: Path) -> Path | None:
    candidate = root / "mobile" / "pubspec.yaml"
    if candidate.exists():
        return candidate
    matches = sorted(root.glob("**/pubspec.yaml"))
    return matches[0] if matches else None


def http(method: str, path: str, body: dict | None = None, timeout: float = 5):
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(
        API + path,
        data=data,
        method=method,
        headers={"Content-Type": "application/json", "Accept": "application/json"},
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode()
            parsed = json.loads(raw) if raw else None
            return resp.status, parsed
    except urllib.error.HTTPError as err:
        raw = err.read().decode()
        try:
            parsed = json.loads(raw) if raw else None
        except json.JSONDecodeError:
            parsed = raw
        return err.code, parsed


def wait_health(proc: subprocess.Popen, seconds: float = 70) -> None:
    deadline = time.time() + seconds
    last = ""
    while time.time() < deadline:
        if proc.poll() is not None:
            out = proc.stdout.read() if proc.stdout else ""
            compact = " ".join(out.split())
            if "error CS" in compact or "Ошибка сборки" in compact:
                raise RuntimeError(f"backend build failed: {compact[-800:]}")
            raise RuntimeError(
                "backend exited "
                f"{proc.returncode}. Keep app.Run() in Program.cs. "
                "In C# top-level programs, records and classes must come AFTER app.Run(). "
                f"Listen on {API}. Output: {compact[-800:]}"
            )
        try:
            status, payload = http("GET", "/health")
            if status == 200:
                return
            last = f"GET /health returned {status} {payload}; keep MapGet(\"/health\")"
        except Exception as err:  # noqa: BLE001
            last = str(err)
        time.sleep(0.3)
    raise RuntimeError(f"backend did not become healthy: {last}")


def _listener_pids() -> list[int]:
    result = subprocess.run(
        ["lsof", "-nP", "-t", f"-iTCP:{API.rsplit(':', 1)[-1]}", "-sTCP:LISTEN"],
        capture_output=True,
        text=True,
    )
    pids = []
    for line in result.stdout.split():
        if line.isdigit():
            pids.append(int(line))
    return pids


def _command_for(pid: int) -> str:
    result = subprocess.run(
        ["ps", "-p", str(pid), "-o", "command="],
        capture_output=True,
        text=True,
    )
    return result.stdout.strip()


def free_api_port() -> None:
    leftovers = []
    for pid in _listener_pids():
        command = _command_for(pid)
        if "mobile-notes" in command or "--urls http://127.0.0.1:5088" in command:
            leftovers.append(pid)
        elif command:
            raise RuntimeError(f"{API} is already used by pid {pid}: {command}")
    for pid in leftovers:
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
    deadline = time.time() + 3
    while leftovers and time.time() < deadline:
        leftovers = [pid for pid in leftovers if _command_for(pid)]
        if leftovers:
            time.sleep(0.1)
    for pid in leftovers:
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    if _listener_pids():
        raise RuntimeError(f"{API} is still in use after cleanup")


def start_backend(root: Path) -> subprocess.Popen:
    csproj = find_csproj(root)
    if csproj is None:
        raise RuntimeError("backend .csproj not found")
    free_api_port()
    env = os.environ.copy()
    env["ASPNETCORE_URLS"] = API
    env["DOTNET_NOLOGO"] = "1"
    proc = subprocess.Popen(
        [
            DOTNET,
            "run",
            "--project",
            str(csproj),
            "--urls",
            API,
            "--nologo",
        ],
        cwd=str(csproj.parent),
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        env=env,
        start_new_session=True,
    )
    wait_health(proc)
    if proc.poll() is not None:
        out = proc.stdout.read() if proc.stdout else ""
        compact = " ".join(out.split())
        if "error CS" in compact or "Ошибка сборки" in compact:
            raise RuntimeError(f"backend build failed: {compact[-800:]}")
        raise RuntimeError(
            "backend exited "
            f"{proc.returncode}. Keep app.Run() in Program.cs. Output: {compact[-800:]}"
        )
    return proc


def stop_backend(proc: subprocess.Popen | None) -> None:
    if proc is None:
        return
    try:
        os.killpg(proc.pid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    try:
        proc.wait(timeout=8)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            proc.kill()
        proc.wait(timeout=4)
    free_api_port()


def dart_sources(mobile: Path) -> str:
    chunks = []
    lib = mobile / "lib"
    if not lib.exists():
        return ""
    for path in lib.rglob("*.dart"):
        chunks.append(path.read_text(encoding="utf-8", errors="replace"))
    return "\n".join(chunks)


def require_keys(step: int, source: str, keys: list[str]) -> None:
    missing = [key for key in keys if f"'{key}'" not in source and f'"{key}"' not in source]
    if missing:
        fail(step, "missing widget keys: " + ", ".join(missing))


def run_flutter(mobile: Path, args: list[str], timeout: int = 180) -> subprocess.CompletedProcess:
    env = os.environ.copy()
    env["PATH"] = str(Path(FLUTTER).parent) + os.pathsep + env.get("PATH", "")
    return subprocess.run(
        [FLUTTER, *args],
        cwd=str(mobile),
        capture_output=True,
        text=True,
        timeout=timeout,
        env=env,
    )


def check_backend(step: int, root: Path) -> None:
    proc = None
    try:
        proc = start_backend(root)
        status, payload = http("GET", "/health")
        if status != 200 or not isinstance(payload, dict) or payload.get("ok") is not True:
            fail(step, f"/health expected ok=true, got {status} {payload}")
        if step == 1:
            return
        status, notes = http("GET", "/notes")
        if status != 200 or not isinstance(notes, list):
            fail(
                step,
                f"GET /notes expected list, got {status} {notes}. "
                "Keep GET /notes working without query parameters.",
            )
        if step == 2:
            return
        status, created = http(
            "POST", "/notes", {"title": "Молоко", "body": "2 литра", "done": False}
        )
        if status not in (200, 201) or not isinstance(created, dict) or "id" not in created:
            fail(step, f"POST /notes failed: {status} {created}")
        note_id = created["id"]
        if created.get("title") != "Молоко":
            fail(step, f"POST /notes title mismatch: {created}")
        if step == 3:
            return
        status, fetched = http("GET", f"/notes/{note_id}")
        if status != 200 or not isinstance(fetched, dict) or fetched.get("id") != note_id:
            fail(step, f"GET /notes/id failed: {status} {fetched}")
        status, missing = http("GET", "/notes/missing-id-xyz")
        if status != 404:
            fail(step, f"GET missing note expected 404, got {status} {missing}")
        if step == 4:
            return
        status, updated = http(
            "PUT",
            f"/notes/{note_id}",
            {"title": "Хлеб", "body": "бородинский", "done": True},
        )
        if status != 200 or not isinstance(updated, dict):
            fail(step, f"PUT /notes/id failed: {status} {updated}")
        if updated.get("title") != "Хлеб" or updated.get("done") is not True:
            fail(step, f"PUT did not persist fields: {updated}")
        if step == 5:
            return
        status, _ = http("DELETE", f"/notes/{note_id}")
        if status not in (200, 204):
            fail(step, f"DELETE /notes/id expected 200/204, got {status}")
        status, gone = http("GET", f"/notes/{note_id}")
        if status != 404:
            fail(step, f"deleted note still available: {status} {gone}")
        if step == 6:
            return
        http("POST", "/notes", {"title": "Яблоки", "body": "зелёные", "done": False})
        http("POST", "/notes", {"title": "Мыло", "body": "хозяйственное", "done": False})
        status, found = http("GET", "/notes?q=" + quote("ябл"))
        if status != 200 or not isinstance(found, list):
            fail(step, f"search failed: {status} {found}")
        titles = [item.get("title") for item in found if isinstance(item, dict)]
        if titles != ["Яблоки"]:
            fail(step, f"search expected only Яблоки, got {titles}")
        if step == 7:
            return
        notes_file = root / "backend" / "notes.json"
        if not notes_file.exists():
            matches = list(root.glob("**/notes.json"))
            notes_file = matches[0] if matches else notes_file
        if not notes_file.exists():
            fail(step, "notes.json was not written")
        saved = json.loads(notes_file.read_text(encoding="utf-8"))
        if not isinstance(saved, list) or not any(
            isinstance(item, dict) and item.get("title") == "Яблоки" for item in saved
        ):
            fail(step, f"notes.json missing persisted note: {saved}")
        stop_backend(proc)
        proc = start_backend(root)
        status, restored = http("GET", "/notes?q=" + quote("ябл"))
        titles = [item.get("title") for item in restored if isinstance(item, dict)]
        if titles != ["Яблоки"]:
            fail(step, f"notes did not survive restart: {titles}")
        if step == 8:
            return
        req = urllib.request.Request(
            API + "/notes",
            method="OPTIONS",
            headers={
                "Origin": "http://localhost:5173",
                "Access-Control-Request-Method": "GET",
            },
        )
        try:
            with urllib.request.urlopen(req, timeout=5) as resp:
                allow = resp.headers.get("Access-Control-Allow-Origin", "")
        except urllib.error.HTTPError as err:
            allow = err.headers.get("Access-Control-Allow-Origin", "")
        if allow not in ("*", "http://localhost:5173"):
            fail(step, f"CORS header missing, got {allow!r}")
        if step == 9:
            return
        status, stats = http("GET", "/notes/stats")
        if status != 200 or not isinstance(stats, dict):
            fail(step, f"GET /notes/stats failed: {status} {stats}")
        for key in ("total", "done", "open"):
            if key not in stats:
                fail(step, f"stats missing {key}: {stats}")
        if stats["total"] != stats["done"] + stats["open"]:
            fail(step, f"stats totals do not add up: {stats}")
    except SystemExit:
        raise
    except Exception as err:  # noqa: BLE001
        fail(step, str(err))
    finally:
        stop_backend(proc)


def check_mobile(step: int, root: Path) -> None:
    pubspec = find_pubspec(root)
    if pubspec is None:
        fail(step, "mobile/pubspec.yaml not found")
    mobile = pubspec.parent
    source = dart_sources(mobile)
    if "Заметки" not in source:
        fail(step, "Russian title Заметки is missing")
    if "NotesApp" not in source:
        fail(step, "NotesApp widget is missing")
    analyze = run_flutter(mobile, ["analyze", "lib", "--no-fatal-infos"])
    if analyze.returncode != 0:
        fail(step, "flutter analyze failed:\n" + (analyze.stdout + analyze.stderr)[-2000:])
    required = {
        11: ["notes-list", "empty-state", "create-note"],
        12: ["notes-list", "empty-state", "create-note", "note-title"],
        13: ["title-field", "body-field", "save-note"],
        14: ["edit-note", "save-note"],
        15: ["delete-note"],
        16: ["search-field"],
        17: ["note-done"],
        18: ["retry", "error-state"],
        19: ["refresh"],
        20: ["create-note", "notes-list"],
    }
    keys = []
    for n in range(11, step + 1):
        keys.extend(required.get(n, []))
    require_keys(step, source, sorted(set(keys)))
    if "API_BASE" not in source and "5088" not in source:
        fail(step, "API base URL is not configured")
    if step >= 12:
        proc = None
        try:
            proc = start_backend(root)
            http("POST", "/notes", {"title": "Проверка", "body": "из теста", "done": False})
            test_dir = mobile / "test"
            test_dir.mkdir(exist_ok=True)
            check_file = test_dir / "independent_notes_check.dart"
            check_file.write_text(WIDGET_TEST, encoding="utf-8")
            result = run_flutter(
                mobile,
                [
                    "test",
                    "test/independent_notes_check.dart",
                    "--dart-define=API_BASE=http://127.0.0.1:5088",
                ],
                timeout=240,
            )
            check_file.unlink(missing_ok=True)
            if result.returncode != 0:
                fail(
                    step,
                    "widget check failed:\n" + (result.stdout + result.stderr)[-2500:],
                )
        except SystemExit:
            raise
        except Exception as err:  # noqa: BLE001
            fail(step, str(err))
        finally:
            stop_backend(proc)
            leftover = mobile / "test" / "independent_notes_check.dart"
            leftover.unlink(missing_ok=True)


WIDGET_TEST = r"""
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:notes_mobile/main.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('notes screen loads from API', (tester) async {
    await tester.pumpWidget(const NotesApp());
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle(const Duration(seconds: 5));
    expect(find.text('Заметки'), findsWidgets);
    expect(find.byKey(const Key('notes-list')), findsOneWidget);
    expect(find.byKey(const Key('create-note')), findsOneWidget);
    expect(find.text('Проверка'), findsWidgets);
  });
}
"""


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("root")
    parser.add_argument("--step", type=int, required=True)
    parser.add_argument("--live", action="store_true")
    args = parser.parse_args()
    root = Path(args.root).resolve()
    step = args.step
    if step < 1 or step > 20:
        raise SystemExit("step must be 1..20")
    snapshot = root / f"step-{step}"
    target = root if args.live or not snapshot.exists() else snapshot
    if step <= 10:
        check_backend(step, target)
    else:
        check_backend(10, target)
        check_mobile(step, target)
    ok(step)


if __name__ == "__main__":
    main()
