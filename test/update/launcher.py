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
