"""Station checks without a database, network or audio device."""
import contextlib
import io
import json
import os
import pty
import runpy
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

module = runpy.run_path("bin/atualizar-cabine")
Station, Refusal = module["Station"], module["Refusal"]


class LauncherTest(unittest.TestCase):
    def test_interrupt_before_migration_reenters_rollback_without_starting_an_update(self):
        class Outage(BaseException):
            pass

        class Offline(Station):
            def inspect(self):
                self.run_dir.mkdir()
                self.old, self.new, self.original_id = "a"*40, "b"*40, "123"

            def query(self, *_):
                return "789"

            def idle(self):
                pass

            def git(self, *args):
                if args[0] == "rev-parse":
                    return "b"*40 if "HEAD" in args else str(self.root)
                return "main" if args[0] == "branch" else ""

            def oid(self, db):
                return "123" if db == self.database else "124"

            def restore(self):
                self.candidate_id = "124"

            def update_code(self):
                (self.root / "deps").rename(self.run_dir / "deps")

            def build(self):
                (self.root / "deps").mkdir()
                raise Outage()

            def rollback(self):
                self.undone = self.old, self.tag
                self.restore_generated()

            backup = check_origin = idle

        with tempfile.TemporaryDirectory() as tmp, contextlib.redirect_stdout(io.StringIO()):
            root = Path(tmp).resolve()
            (root / "deps").mkdir()
            (root / "deps/old").touch()
            first = Offline(root)
            with self.assertRaises(Outage):
                first.update()
            again = Offline(root)
            again.inspect = Mock(side_effect=AssertionError("started another upgrade"))
            self.assertIsNone(again.update())
            again.inspect.assert_not_called()
            self.assertEqual(again.undone, ("a"*40, first.tag))
            self.assertTrue((root / "deps/old").exists())
            self.assertFalse(again.pending.exists())

    def test_bin_dev_opens_the_booth_on_the_documented_browser_origin(self):
        # The numeric probe address has separate localStorage from localhost.
        here, mask = os.getcwd(), os.umask(0o022)
        self.addCleanup(os.umask, mask)
        self.addCleanup(os.chdir, here)
        with tempfile.TemporaryDirectory() as tmp:
            station = Mock(base=Path(tmp), port=4003, root=Path(tmp).resolve())
            opened = []
            station.update.return_value = True
            output = io.StringIO()
            main = module["main"]
            with patch.dict(main.__globals__, Station=lambda _: station), patch.object(
                sys, "argv", ["atualizar-cabine"]
            ), patch.object(Station, "run", side_effect=AssertionError), patch(
                "signal.signal"
            ), patch("os.execv", lambda *command: opened.append((command, os.getcwd(), os.umask(0o022)))
                     ), contextlib.redirect_stdout(output):
                main()
            self.assertIn("http://localhost:4003", output.getvalue())
            # Songs downloaded tonight keep the permissions they have on any other day.
            self.assertEqual(opened, [(("bin/dev", ["bin/dev"]), str(station.root), 0o022)])

    def test_missing_or_truncated_resource_does_not_pass_a_valid_html_response(self):
        for bad, code, content in [("/assets/css/app.css", 404, b""), ("/assets/js/app.js", 200, b"x")]:
            with self.subTest(path=bad), tempfile.TemporaryDirectory() as tmp:
                station = Station.__new__(Station)
                station.root = Path(tmp)
                assets = {"/assets/js/app.js": b"good script", "/assets/css/app.css": b"good style"}
                for path, data in assets.items():
                    target = station.root / ("priv/static" + path)
                    target.parent.mkdir(parents=True, exist_ok=True)
                    target.write_bytes(data)
                station.assets = assets
                connection = Mock()

                def response(method, path):
                    self.assertEqual(method, "GET")
                    result = connection.getresponse.return_value
                    result.status = code if path == bad else 200
                    result.read.return_value = content if path == bad else assets.get(path, b"phx-live")

                connection.request.side_effect = response
                with patch("http.client.HTTPConnection", return_value=connection), self.assertRaises(Refusal):
                    station.health()


class Outage(BaseException):
    """The process is gone. Nothing unwinds."""


class Toy(Station):
    """A real Git checkout. The two databases are lists, shared like one server."""
    cut = None
    applied = {}

    def check_origin(self): pass
    def stopped(self): pass
    def idle(self): pass
    def cluster(self): return "789"
    def oid(self, name): return self.names.get(name, "")
    def columns(self, name): return ["tracks.title"]
    def inventory(self, name, original=None): return "\n".join(self.rows[self.oid(name)])
    def snapshot(self, name): return (1, 0, 0, self.inventory(name))
    def mix(self, *args, start=False): pass

    def query(self, db, sql):
        return {"SELECT version FROM schema_migrations": self.applied.get(self.oid(db), "1"),
                "SELECT pg_database_size(current_database())": "1000"}[sql]

    def pg(self, _binary, _db, *_args):
        self.archive.write_bytes(b"PGDMP")

    def restore(self):
        self.names[self.copy], self.candidate_id = "101", "101"
        self.rows["101"] = list(self.rows["100"])

    def build(self):
        for rel in self.generated:
            (self.root / rel).mkdir(parents=True, exist_ok=True)

    def migrate(self):
        if self.cut == "migrate":
            raise Outage()
        super().migrate()

    def swap(self, source, saved):
        self.names[saved] = self.names.pop(self.database)
        self.names[self.database] = self.names.pop(source)

    def boot(self):
        self.server = subprocess.Popen(["sleep", "20"], start_new_session=True)
        if self.cut == "boot":
            self.stop()
            raise Outage()


def git(cwd, *args):
    return subprocess.check_output(["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid",
                                    "-c", "commit.gpgsign=false", *args],
                                   cwd=cwd, text=True, stderr=subprocess.DEVNULL).strip()


class RecoveryTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="cabine á ")
        self.addCleanup(tmp.cleanup)
        self.top = Path(tmp.name).resolve()
        remote, author, self.root = self.top / "remote.git", self.top / "author", self.top / "station"
        git(self.top, "init", "-q", "--bare", "-b", "main", str(remote))
        git(self.top, "init", "-q", "-b", "main", str(author))
        git(author, "remote", "add", "origin", str(remote))
        for name, text in {".gitignore": "deps\n_build\npriv/static\n", "a.ex": "old", "z/b.ex": "old",
                           "priv/repo/migrations/1_first.exs": ""}.items():
            (author / name).parent.mkdir(parents=True, exist_ok=True)
            (author / name).write_text(text)
        git(author, "add", "-A")
        git(author, "commit", "-qm", "old")
        git(author, "push", "-q", "origin", "main")
        git(self.top, "clone", "-q", str(remote), str(self.root))
        self.old = git(self.root, "rev-parse", "HEAD")
        for name in ("a.ex", "z/b.ex"):
            (author / name).write_text("new")
        git(author, "commit", "-qam", "new")
        git(author, "push", "-q", "origin", "main")
        (self.root / "deps").mkdir()
        self.names, self.rows = {"beatgrid_dev": "100"}, {"100": ["song"]}

    def station(self, cut=None):
        app = Toy(self.root)
        app.names, app.rows, app.cut = self.names, self.rows, cut
        self.addCleanup(app.stop)
        return app

    def library(self):
        return self.rows[self.names["beatgrid_dev"]]

    def attempt(self, app):
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            try:
                result = app.update()
            except Refusal as error:
                print(error)
                result = error
        return result, output.getvalue()

    def outage(self, cut="boot"):
        app = self.station(cut)
        with self.assertRaises(Outage), contextlib.redirect_stdout(io.StringIO()):
            app.update()
        return app

    def test_work_done_after_an_interrupted_swap_stays_in_the_library(self):
        # bin/dev opens the swapped copy without a word. The DJ plays a party on it.
        first = self.outage()
        self.library().append("a note from the party")
        result, output = self.attempt(self.station())
        self.assertIn("a note from the party", self.library())
        self.assertIsNone(result)
        self.assertNotEqual(git(self.root, "rev-parse", "HEAD"), self.old)
        self.assertIn(first.previous, output)
        self.assertFalse(first.pending.exists())

    def test_a_new_version_opened_before_the_swap_stays_with_the_library_it_migrated(self):
        # bin/dev applies the migrations by itself, and the DJ may not touch a song.
        self.addCleanup(Toy.applied.clear)
        for name, use in [("migrated", lambda: Toy.applied.update({"100": "1\n2"})),
                          ("edited", lambda: self.library().append("a note from the party"))]:
            with self.subTest(name):
                first = self.outage("migrate")
                use()
                kept = list(self.library())
                result, output = self.attempt(self.station())
                self.assertIsNone(result)
                self.assertNotEqual(git(self.root, "rev-parse", "HEAD"), self.old)
                self.assertEqual((self.names["beatgrid_dev"], self.library()), ("100", kept))
                self.assertNotIn("anteriores mantidos", output)
                self.assertIn("Nada foi desfeito", output)
                self.assertFalse(first.pending.exists())
                git(self.root, "reset", "-q", "--hard", self.old)
                Toy.applied.clear()

    def test_an_unused_interruption_before_the_swap_goes_back(self):
        self.outage("migrate")
        result, output = self.attempt(self.station())
        self.assertIsNone(result)
        self.assertEqual(git(self.root, "rev-parse", "HEAD"), self.old)
        self.assertIn("anteriores mantidos", output)

    def test_a_journal_without_the_inventory_never_replaces_the_library_in_use(self):
        first = self.outage()
        data = json.loads(first.pending.read_text())
        data.pop("migrated", None)
        first.pending.write_text(json.dumps(data))
        _, output = self.attempt(self.station())
        self.assertEqual(self.names["beatgrid_dev"], "101")
        self.assertIn(first.previous, output)

    def test_a_failed_check_says_where_the_later_work_is(self):
        app = self.station()

        def verify():
            self.library().append("an edit from a forgotten tab")
            raise Refusal("changed")

        app.verify = verify
        result, output = self.attempt(app)
        self.assertIs(result, False)
        self.assertEqual(self.library(), ["song"])
        self.assertIn("an edit from a forgotten tab", self.rows[self.names[app.copy]])
        self.assertIn(app.copy, output)

    def test_a_reason_that_passes_asks_for_the_same_command_and_then_goes_back(self):
        self.outage()
        for step, error, words in [("cluster", "Falhou o programa psql.", "Ligue o banco e repita"),
                                   ("idle", "A porta da cabine está ocupada.", "ocupada. Depois, repita")]:
            app = self.station()
            setattr(app, step, Mock(side_effect=Refusal(error)))
            result, output = self.attempt(app)
            self.assertIsInstance(result, Refusal)
            self.assertIn(words, output)
            self.assertNotIn("incompleto", output)
            self.assertTrue(app.pending.exists())
        self.assertIsNone(self.attempt(self.station())[0])
        self.assertEqual(self.names["beatgrid_dev"], "100")
        self.assertEqual(git(self.root, "rev-parse", "HEAD"), self.old)

    def test_a_checkout_stopped_between_two_files_is_not_the_previous_version(self):
        (self.root / "z").chmod(0o500)
        self.addCleanup((self.root / "z").chmod, 0o700)
        result, output = self.attempt(self.station())
        self.assertEqual((self.root / "a.ex").read_text(), "new")
        self.assertIsInstance(result, Refusal)
        self.assertNotIn("anteriores mantidos", output)

    def test_closing_the_terminal_window_still_goes_back(self):
        pid, window = pty.fork()
        if pid == 0:
            app = self.station()
            app.verify = lambda: (print("SERVER", app.server.pid, "READY", flush=True), time.sleep(15))
            main = module["main"]
            main.__globals__["Station"] = lambda _root: app
            sys.argv = ["atualizar-cabine", str(self.root)]
            try:
                main()
            finally:
                os._exit(0)
        os.write(window, b"PARADA\n")
        seen = b""
        while b"READY" not in seen:
            seen += os.read(window, 4096)
        os.close(window)
        os.waitpid(pid, 0)
        self.assertEqual(git(self.root, "rev-parse", "HEAD"), self.old)
        with self.assertRaises(ProcessLookupError):
            os.kill(int(seen.split(b"SERVER")[1].split()[0]), 0)

    def test_fetch_can_use_the_ssh_agent_and_does_not_need_one(self):
        with patch.dict(os.environ, SSH_AUTH_SOCK="/agent"):
            self.assertEqual(self.station().env.get("SSH_AUTH_SOCK"), "/agent")
            del os.environ["SSH_AUTH_SOCK"]
            self.assertNotIn("SSH_AUTH_SOCK", self.station().env)

    def test_restore_drops_only_the_setting_that_server_16_does_not_know(self):
        tools, received = self.top / "bin", self.top / "received.sql"
        tools.mkdir()
        setting = "SET transaction_timeout = 0;\n"
        before, after = "\\restrict x\n\nSET lock_timeout = 0;\n", (
            "SET client_encoding = 'UTF8';\nSET row_security = off;\n\n"
            "COPY public.notes (body) FROM stdin;\n" + setting + "ação\n\\.\n")
        app = self.station()
        app.env["PATH"] = str(tools) + ":" + app.env["PATH"]
        app.query, app.require_same = Mock(), Mock()
        app.pg = lambda *args, **options: Station.pg(app, *args, **options)

        def tool(name, text):
            (tools / name).write_text("#!/bin/sh\n" + text)
            (tools / name).chmod(0o755)

        tool("psql", f"cat > '{received}'\n")
        for client, preamble in [(16, before), (18, before + setting)]:
            with self.subTest(client=client):
                (self.top / "dump.sql").write_text(preamble + after)
                # Connected straight to server 16, client 18 stops at that setting.
                tool("pg_restore", f"""[ "$1" = -f ] || exit 1\ncat '{self.top}/dump.sql'\n""")
                Station.restore(app)
                self.assertEqual(received.read_text(), before + after)
        tool("pg_restore", "echo 'SELECT 1;'; exit 1\n")
        with self.assertRaises(Refusal):
            Station.restore(app)

    def test_a_failed_program_leaves_a_private_reason_without_the_password(self):
        app = self.station()
        previous = os.umask(0o022)
        self.addCleanup(os.umask, previous)
        with self.assertRaises(Refusal) as refused:
            app.run(["sh", "-c", "echo 'no route, password postgres' >&2; exit 1"])
        log = app.base / "programas.log"
        self.assertIn(str(log), str(refused.exception))
        app.run(["sh", "-c", "echo 'port taken, password postgres' >&2"], start=True).wait(5)
        deadline = time.monotonic() + 5
        while "port taken" not in log.read_text() and time.monotonic() < deadline:
            time.sleep(.05)
        self.assertIn("no route", log.read_text())
        self.assertIn("port taken", log.read_text())
        self.assertNotIn("postgres", log.read_text())
        self.assertEqual(log.stat().st_mode & 0o777, 0o600)

    def test_space_is_checked_before_the_code_moves(self):
        gigabyte = 1024**3
        with (self.top / "elsewhere").open("wb") as output:
            output.truncate(50 * gigabyte)  # Sparse. Only a link reaches it.
        (self.root / "deps/link").symlink_to(self.top / "elsewhere")
        with (self.root / "deps/old").open("wb") as output:
            output.truncate(2 * gigabyte)
        self.assertFalse((self.root / "_build").exists())
        usage = module["main"].__globals__["shutil"]
        app = self.station()
        with patch.object(usage, "disk_usage", return_value=Mock(free=2 * gigabyte)):
            result, output = self.attempt(app)
        self.assertIs(result, False)
        self.assertFalse(app.changed)
        self.assertIn("4 GB livres", output)
        app = self.station()
        app.verify = Mock(side_effect=Refusal("far enough"))
        with patch.object(usage, "disk_usage", return_value=Mock(free=4 * gigabyte)):
            self.attempt(app)
        self.assertTrue(app.changed)


if __name__ == "__main__":
    unittest.main()
