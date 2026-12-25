"""Station checks without a checkout, database, network or audio device."""
import contextlib
import io
import runpy
import sys
import tempfile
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

    def test_keep_documented_browser_origin(self):
        # The numeric probe address has separate localStorage from localhost.
        with tempfile.TemporaryDirectory() as tmp:
            station = Mock(base=Path(tmp), port=4003)
            station.update.return_value = True
            output = io.StringIO()
            main = module["main"]
            with patch.dict(main.__globals__, Station=lambda _: station), patch.object(
                sys, "argv", ["atualizar-cabine"]
            ), patch.object(Station, "run", side_effect=AssertionError), patch(
                "signal.signal"
            ), patch("os.umask"), contextlib.redirect_stdout(output):
                main()
            self.assertIn("http://localhost:4003", output.getvalue())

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


if __name__ == "__main__":
    unittest.main()
