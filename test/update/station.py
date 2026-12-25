"""Hosted PostgreSQL + real migrations, an old checkout and a loopback-only Phoenix."""
import os
import runpy
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

assert os.environ.get("GITHUB_ACTIONS") == "true" and os.environ.get("RUNNER_ENVIRONMENT") == "github-hosted"
ROOT = Path.cwd()
OLD = "537fd635b6cdd328aad815dcd08b93445a0d5f14"
Station = runpy.run_path("bin/atualizar-cabine")["Station"]
PHASES = "inspect backup restore update build migrate activate boot verify".split()


def command(*args, cwd=ROOT):
    return subprocess.check_output(args, cwd=cwd, text=True).strip()


class Bench(Station):
    mode = "test"
    database = "beatgrid_test"
    port = 48913

    def check_origin(self):
        assert Path(self.git("remote", "get-url", "origin")) == self.root.parent / "upstream.git"

    def build(self):
        # The runner built this exact target. Keep its cache separate from the old checkout.
        for rel in self.generated:
            source = ROOT / rel
            if source.is_dir():
                shutil.copytree(source, self.root / rel, symlinks=True, dirs_exist_ok=True)
        super().build()

    def completed(self, name):
        super().completed(name)
        self.events.append(name)
        if name == self.fault:
            raise OSError("injected failure after " + name)
        if name == "backup" and self.fault == "truncated":
            self.archive.write_bytes(self.archive.read_bytes()[:128])
        if name == "boot" and self.fault == "lost_mark":
            self.query(self.database, "UPDATE tracks SET cue_points = '{}'")
        if name == "migrate" and self.fault == "rating_only":
            self.query(self.database, "UPDATE tracks SET rating = 9")
        if name == "boot" and self.fault == "after_boot":
            self.query(self.database, "UPDATE tracks SET rating = 5")
        if name == "verify" and self.fault == "no_release":
            self.server.terminate()
            self.server.wait(timeout=15)
        if name == "migrate" and self.fault == "late_write":
            self.query(self.database, "UPDATE tracks SET personal_note = 'late edit'")


class UpdateTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        temp = tempfile.TemporaryDirectory(prefix="cabine á ")
        cls.addClassCleanup(temp.cleanup)
        cls.root = Path(temp.name) / "station"
        cls.new = command("git", "rev-parse", "HEAD")
        remote = cls.root.parent / "upstream.git"
        command("git", "init", "-q", "--bare", "-b", "main", str(remote))
        command("git", "push", "--quiet", str(remote), "HEAD:refs/heads/main")
        command("git", "clone", "--quiet", str(remote), str(cls.root))
        command("git", "switch", "-C", "main", OLD, cwd=cls.root)
        for rel in ("deps", "_build"):
            shutil.copytree(ROOT / rel, cls.root / rel, symlinks=True)
        cls.old = cls.instance()
        cls.old.mix("deps.get", "--check-locked")
        cls.old.mix("ecto.create", "--quiet")
        cls.old.mix("ecto.migrate", "--quiet")
        cls.old.query(cls.old.database, """
          INSERT INTO tracks(id, filename, rel_path, format, cue_points, integrity_checked_at, inserted_at, updated_at)
          VALUES ('00000000-0000-4000-8000-000000000001','Ação.wav','Ação.wav','wav',
            ARRAY['{"ms":0,"type":"intro"}','{"ms":1250,"type":"manual"}']::jsonb[], now(), now(), now()),
            (gen_random_uuid(),'B.wav','B.wav','wav','{}', now(), now(), now());
          INSERT INTO mixes(id,source,source_url,title,status,inserted_at,updated_at)
            VALUES (gen_random_uuid(),'youtube','https://recording.invalid/1','Set gravado','ready',now(),now());
          INSERT INTO rec_sets(id,name,inserted_at,updated_at) VALUES
            ('00000000-0000-4000-8000-000000000002','Ordem',now(),now());
          INSERT INTO rec_set_tracks(id,rec_set_id,track_id,position,inserted_at,updated_at)
            SELECT gen_random_uuid(),'00000000-0000-4000-8000-000000000002',id,
                   row_number() OVER (ORDER BY filename),now(),now() FROM tracks;
        """)
        cls.old_id = cls.old.oid(cls.old.database)
        cls.baseline = cls.old.snapshot(cls.old.database)
        assert cls.baseline[:3] == (2, 1, 2)

    @classmethod
    def instance(cls, fault=None):
        app = Bench(cls.root)
        app.fault, app.events = fault, []
        return app

    def check_old(self, app):
        self.assertEqual(app.git("rev-parse", "HEAD"), OLD)
        self.assertEqual(app.oid(app.database), self.old_id)
        self.assertEqual(app.snapshot(app.database), self.baseline)
        self.assertEqual(app.query(app.database, "SELECT count(integrity_checked_at) FROM tracks"), "2")
        self.assertTrue((self.root / "deps/phoenix").is_dir())
        self.assertFalse((self.root / "priv/static/assets").exists())
        app.idle()

    def test_a_additive_wave(self):
        app = self.instance()
        app.inspect()
        app.backup()
        app.restore()
        # Rehearse the optional waveform expansion even when its migration
        # has not landed on the target branch yet. Only touch the restore.
        app.query(app.copy, "ALTER TABLE mixes ADD COLUMN wave bytea")
        self.assertEqual(app.snapshot(app.copy), self.baseline)
        app.query(app.copy, "UPDATE mixes SET wave=decode('00010203', 'hex')")
        self.assertNotEqual(app.snapshot(app.copy), self.baseline)
        self.check_old(app)
        print("WAVE OK null expansion and subsequent payload change", flush=True)

    def test_a_guards(self):
        app = self.instance()
        (self.root / "README.md").write_text("uncommitted")
        self.assertFalse(app.update())
        self.assertEqual((self.root / "README.md").read_text(), "uncommitted")
        command("git", "restore", "README.md", cwd=self.root)
        app.query(app.database, "INSERT INTO oban_jobs(queue,worker,state,args) VALUES ('youtube','Download','executing','{}')")
        self.assertFalse(self.instance().update())
        app.query(app.database, "DELETE FROM oban_jobs WHERE worker='Download'")
        import socket
        with socket.socket() as s:
            s.bind(("127.0.0.1", app.port))
            s.listen()
            self.assertFalse(self.instance().update())
        self.check_old(app)

    def test_b_rollback(self):
        for name in PHASES + ["truncated", "lost_mark", "late_write", "after_boot", "rating_only", "no_release"]:
            with self.subTest(name=name):
                app = self.instance(name)
                try:
                    self.assertFalse(app.update())
                finally:
                    app.stop()
                phase = {
                    "truncated": "backup", "lost_mark": "boot", "late_write": "migrate",
                    "rating_only": "migrate", "after_boot": "boot", "no_release": "verify",
                }.get(name, name)
                self.assertEqual(app.events, PHASES[:PHASES.index(phase)+1])
                if name == "late_write":
                    self.assertEqual(app.query(app.database, "SELECT count(*) FROM tracks WHERE personal_note='late edit'"), "2")
                    app.query(app.database, "UPDATE tracks SET personal_note=NULL")
                if name == "rating_only":
                    self.assertEqual(app.query(app.database, "SELECT count(*) FROM tracks WHERE rating=9"), "2")
                    app.query(app.database, "UPDATE tracks SET rating=NULL")
                self.check_old(app)
                print("ROLLBACK OK", name, flush=True)

    def test_c_success(self):
        app = self.instance()
        try:
            self.assertTrue(app.update())
            self.assertEqual(app.events, PHASES)
            self.assertEqual(app.git("rev-parse", "HEAD"), self.new)
            self.assertEqual(app.oid(app.previous), self.old_id)
            self.assertEqual(app.snapshot(app.database), self.baseline)
            self.assertEqual(app.query(app.database, "SELECT count(integrity_checked_at) FROM tracks"), "0")
            versions = app.query(app.database, "SELECT version FROM schema_migrations").splitlines()
            self.assertEqual(sorted(versions), sorted(app.versions))
            if "20261225003000" in versions:
                self.assertEqual(app.query(app.database, "SELECT title FROM mixes WHERE wave IS NULL"), "Set gravado")
            app.health()
            self.assertTrue(app.archive.is_file())
            self.assertTrue((app.run_dir / "ready.live").is_file())
            self.assertIn("20261224180000", app.versions)
            self.assertIn("20261224220000", app.versions)
            self.assertIn("20261225003000", app.versions)
            self.assertEqual(app.query(app.database, "SELECT title FROM mixes WHERE wave IS NULL"), "Set gravado")
            print("HEALTHY 2 tracks, 1 set, 2 markers and original database retained", flush=True)
        finally:
            app.stop()


if __name__ == "__main__":
    unittest.main(verbosity=2)
