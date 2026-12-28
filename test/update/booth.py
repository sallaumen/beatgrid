"""The update as the DJ runs it: development mode, his own settings, a Terminal, then bin/dev."""
import os
import pty
import re
import runpy
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import urllib.request
from pathlib import Path

assert os.environ.get("GITHUB_ACTIONS") == "true" and os.environ.get("RUNNER_ENVIRONMENT") == "github-hosted"
ROOT = Path.cwd()
INSTALLED = "4022e1ad67a0c2469f5e3a06a6517091dd1ddad9"
CLEAN = {k: os.environ[k] for k in ("HOME", "PATH")} | {"LANG": "en_US.UTF-8", "TERM": "dumb",
                                                          "PGPASSWORD": "postgres"}


def command(*args, cwd=ROOT, **options):
    return subprocess.check_output(args, cwd=cwd, text=True, env=CLEAN, **options).strip()


def psql(sql, db="beatgrid_dev"):
    return command("psql", "-h", "127.0.0.1", "-p", "5434", "-U", "postgres", "-d", db, "-XAtq",
                   "-v", "ON_ERROR_STOP=1", "-c", sql)


def update(root):
    """The real command. Only the address of the repository belongs to the rehearsal."""
    module = runpy.run_path(str(ROOT / "bin/atualizar-cabine"))
    module["Station"].check_origin = lambda self: None
    sys.argv = ["atualizar-cabine", str(root)]
    try:
        sys.exit(module["main"]())
    except module["Refusal"] as error:
        sys.exit(str(error))


class Terminal:
    def __init__(self, *args):
        self.pid, self.screen = pty.fork()
        if self.pid == 0:
            os.execve(sys.executable, [sys.executable, __file__, *args], os.environ | CLEAN)
        self.seen = ""

    def until(self, words, seconds):
        deadline = time.monotonic() + seconds
        while not re.search(words, self.seen):
            assert time.monotonic() < deadline, f"no {words!r} on the screen"
            if select.select([self.screen], [], [], 1)[0]:
                try:
                    text = os.read(self.screen, 65536).decode("utf8", "replace")
                except OSError:  # The program closed the Terminal.
                    text = ""
                assert text, f"the program ended before {words!r}"
                print(text, end="", flush=True)
                self.seen += text
        self.seen, seen = "", self.seen
        return seen

    def type(self, text):
        os.write(self.screen, text.encode() + b"\n")

    def end(self):
        os.killpg(self.pid, signal.SIGKILL)
        os.waitpid(self.pid, 0)
        os.close(self.screen)


def main():
    with tempfile.TemporaryDirectory(prefix="cabine á ", ignore_cleanup_errors=True) as top:
        remote, root = Path(top) / "upstream.git", Path(top) / "beatgrid"
        command("git", "init", "-q", "--bare", "-b", "main", str(remote))
        command("git", "push", "--quiet", str(remote), "HEAD:refs/heads/main")
        command("git", "clone", "--quiet", str(remote), str(root))
        command("git", "switch", "-q", "-C", "main", INSTALLED, cwd=root)
        command("git", "branch", "-q", "--set-upstream-to=origin/main", cwd=root)
        new = command("git", "rev-parse", "HEAD")
        (root / ".env").write_text("# settings of this computer\nBEATGRID_DB_PORT = 5434\n")
        if (ROOT / "deps").is_dir():
            shutil.copytree(ROOT / "deps", root / "deps", symlinks=True)
        dev = CLEAN | {"MIX_ENV": "dev"}
        for task in (["deps.get", "--check-locked"], ["ecto.create"], ["ecto.migrate"]):
            subprocess.run(["mix", *task], cwd=root, env=dev, check=True)
        psql("""
          INSERT INTO tracks(id, filename, rel_path, format, content_sha256, cue_points, inserted_at, updated_at)
            SELECT gen_random_uuid(), 'Faixa ' || n || '.mp3', 'MPB/Faixa ' || n || '.mp3', 'mp3', md5(n::text),
                   ARRAY[jsonb_build_object('ms', n, 'type', 'manual')], now(), now()
            FROM generate_series(1, 900) n;
          INSERT INTO rec_sets(id, name, inserted_at, updated_at)
            SELECT gen_random_uuid(), 'Set ' || n, now(), now() FROM generate_series(1, 30) n;
          INSERT INTO oban_jobs(queue, worker, state, args)
            VALUES ('default', 'Beatgrid.Workers.DbBackupWorker', 'available', '{}');
        """)
        library = "SELECT md5(string_agg(t::text, '' ORDER BY id)) FROM (SELECT id, rel_path, cue_points FROM tracks) t"
        before = psql(library)

        terminal = Terminal("update", str(root))
        try:
            shown = terminal.until("Digite PARADA", 120)
            assert "900 músicas, 30 sets e 900 marcas" in shown, shown
            terminal.type("PARADA")
            shown = terminal.until(r"iex\(\d+\)>", 1500)
            assert "Atualização concluída" in shown, shown
            page = urllib.request.urlopen("http://localhost:4003/", timeout=60)
            assert page.status == 200 and b"phx-" in page.read()
            # The server that only proved the new version kept these paused for good.
            for queue in ("youtube", "imports", "analysis"):
                terminal.type(f'IO.puts("QUEUE {queue} " <> inspect(Oban.check_queue(queue: :{queue}).paused))')
                assert re.search(f"QUEUE {queue} false", terminal.until(f"QUEUE {queue} (true|false)", 60))
            terminal.type("System.stop()")
            os.waitpid(terminal.pid, 0)
        except BaseException:
            terminal.end()
            raise

        assert command("git", "rev-parse", "HEAD", cwd=root) == new
        assert psql(library) == before
        kept = psql("SELECT datname FROM pg_database WHERE datname LIKE 'beatgrid_previous_%'", "postgres").splitlines()
        assert len(kept) == 1 and psql(library, kept[0]) == before
        assert not (root / ".git/station-updates/pending.json").exists()
        again = Terminal("update", str(root))
        again.until("já está na versão mais nova", 120)
        os.waitpid(again.pid, 0)
        print("BOOTH OK 900 songs, 30 sets, development mode, queues running", flush=True)


if __name__ == "__main__":
    if sys.argv[1:2] == ["update"]:
        update(sys.argv[2])
    main()
