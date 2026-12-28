"""Hosted PostgreSQL + real migrations, an old checkout and a loopback-only Phoenix."""
import os
import signal
import sys
import runpy
import shutil
import subprocess
import tempfile
import unittest
import unittest.mock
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
        assert Path(self.git("remote", "get-url", "origin")).samefile(self.root.parent / "upstream.git")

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
        if name == "verify" and self.fault == "died":
            self.server.terminate()
            self.server.wait(timeout=15)
        if name == "migrate" and self.fault == "late_write":
            self.query(self.database, "UPDATE tracks SET personal_note = 'late edit'")


class Blackout(Bench):
    def cut(self, phase):
        if self.fault == phase:
            # Simulate loss of both processes. Do not unwind Station.update.
            self.stop()
            os.kill(os.getpid(), signal.SIGKILL)

    def completed(self, name):
        self.cut(name)
        if self.fault == "undo" and name == "activate":
            raise OSError("undo")

    def git(self, *args):
        result = super().git(*args)
        if args[0] == "merge":
            self.cut("checkout")
        if args[0] == "reset":
            self.cut("undo")
        return result

    def pg(self, binary, db, *args, archive=None):
        if self.fault == "partial_backup" and binary == "pg_dump":
            self.archive.write_bytes(b"PGDMP")
            self.cut(self.fault)
        if self.fault == "partial_restore" and archive:
            self.query(self.copy, "CREATE TABLE interrupted(id bigint)")
            self.cut(self.fault)
        return super().pg(binary, db, *args, archive=archive)

    def migrate(self):
        if self.fault == "partial_migration":
            self.query(self.copy, "ALTER TABLE tracks ADD COLUMN interrupted bigint")
            self.cut("partial_migration")
        super().migrate()

    def swap(self, source, saved):
        super().swap(source, saved)
        self.cut("rename")

    def finish(self, phase=None):
        self.cut("commit")
        super().finish(phase)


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
          INSERT INTO operations(id,track_id,kind,batch_id,inserted_at,updated_at)
            SELECT gen_random_uuid(),id,'move',gen_random_uuid(),now(),now() FROM tracks;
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
        # An earlier test may have updated the installation by the time this is compared.
        cls.columns = cls.old.columns(cls.old.database)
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
        app.query(app.copy, """
          ALTER TABLE operations ADD COLUMN recording_sha256 text, ADD COLUMN source_sha256 text,
            ADD COLUMN recorded_order bigint;
          CREATE SEQUENCE operations_recorded_order_seq AS bigint OWNED BY operations.recorded_order;
          ALTER TABLE operations ALTER COLUMN recorded_order SET DEFAULT nextval('operations_recorded_order_seq');
        """)
        self.assertEqual(app.snapshot(app.copy), self.baseline)
        # What the migrated copy gains later is not in the original. The whole
        # inventory of the copy still sees it.
        whole = app.inventory(app.copy)
        for column, value in [("recording_sha256", "''"), ("source_sha256", "'abc'"), ("recorded_order", "0")]:
            app.query(app.copy, f"UPDATE operations SET {column}={value}")
            self.assertNotEqual(app.inventory(app.copy), whole)
            app.query(app.copy, f"UPDATE operations SET {column}=NULL")
        app.query(app.copy, "UPDATE mixes SET wave=decode('00010203', 'hex')")
        self.assertNotEqual(app.inventory(app.copy), whole)
        self.check_old(app)
        print("WAVE OK null expansion and subsequent payload change", flush=True)

    def test_a_later_migration(self):
        # The script installed with the project is older than the migrations it
        # applies next. It cannot know the name of a new table or column.
        app = self.instance()
        app.inspect()
        app.backup()
        app.restore()
        app.query(app.copy, """
          ALTER TABLE tracks ADD COLUMN future_note text, ADD COLUMN future_flag boolean NOT NULL DEFAULT false;
          CREATE TABLE future_things(id uuid);
        """)
        app.require_same(app.copy)
        app.query(app.copy, "UPDATE tracks SET rating = 3")
        with self.assertRaisesRegex(Exception, "mudaram"):
            app.require_same(app.copy)
        app.query(app.copy, "UPDATE tracks SET rating = NULL")
        app.require_same(app.copy)
        app.query(app.copy, "DROP TABLE rec_set_tracks CASCADE")
        with self.assertRaisesRegex(Exception, "Falta uma tabela"):
            app.require_same(app.copy)
        self.check_old(app)
        print("LATER MIGRATION OK new table and columns, changed row and missing table", flush=True)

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

    def publish(self):
        # The same tree in another revision. An update needs one.
        remote = self.root.parent / "upstream.git"
        new = command("git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit-tree",
                      "main^{tree}", "-p", "main", "-m", "next", cwd=remote)
        command("git", "update-ref", "refs/heads/main", new, cwd=remote)
        return new

    def blackout(self, phase):
        child = subprocess.run([sys.executable, __file__, "outage", str(self.root), phase])
        self.assertEqual(child.returncode, -signal.SIGKILL, phase)

    def test_a_outage(self):
        for name in PHASES + ["partial_backup", "partial_restore", "checkout", "partial_migration", "rename", "undo"]:
            self.blackout(name)
            app = self.instance()
            self.assertTrue(app.pending.is_file())
            if name == "rename":
                # A different cluster can reuse OIDs. Leave both versions intact.
                wrong_cluster = self.instance()
                wrong_cluster.cluster = lambda: "other"
                with self.assertRaisesRegex(Exception, "Retorno incompleto"):
                    wrong_cluster.update()
                self.assertNotEqual(app.oid(app.database), self.old_id)
                self.assertTrue(app.pending.is_file())
            if name == "migrate":
                readme = self.root / "README.md"
                content = readme.read_bytes()
                readme.write_text("local edit")
                with self.assertRaises(Exception):
                    self.instance().update()
                self.assertEqual(readme.read_text(), "local edit")
                self.assertTrue(app.pending.is_file())
                readme.write_bytes(content)
            self.assertIsNone(app.update())
            self.assertEqual(app.events, [])
            self.assertFalse(app.pending.exists())
            self.check_old(app)
            print("REENTRY OK", name, flush=True)

    def test_a_permissions(self):
        app = self.instance()
        app.base.chmod(0o500)
        try:
            self.assertFalse(app.update())
            self.assertEqual(app.events, [])
        finally:
            app.base.chmod(0o700)
        self.check_old(app)
        print("PERMISSION DENIED OK", flush=True)

    @unittest.skipUnless(sys.platform == "darwin", "macOS bounded disk image")
    def test_a_space(self):
        with tempfile.TemporaryDirectory(prefix="espaço livre ") as tmp:
            image, mount = Path(tmp) / "test.dmg", Path(tmp) / "cópia"
            command("hdiutil", "create", "-size", "96m", "-fs", "HFS+", "-volname", "scratch", str(image))
            command("hdiutil", "attach", "-nobrowse", "-mountpoint", str(mount), str(image))
            try:
                self.assertNotEqual(mount.stat().st_dev, mount.parent.stat().st_dev)
                self.assertLess(shutil.disk_usage(mount).total, 128 * 1024**2)
                app = self.instance()
                app.base = mount
                app.paths(app.tag)
                with (mount / "padding").open("wb") as out:
                    for _ in range(128):
                        if shutil.disk_usage(mount).free < 3 * 1024**2:
                            break
                        out.write(b"x" * 1024**2)
                        out.flush()
                self.assertLess(shutil.disk_usage(mount).free, 3 * 1024**2)
                self.assertFalse(app.update())
                self.assertEqual(app.events, ["inspect"])
                self.assertFalse(app.pending.exists())
                self.check_old(app)
                print("LOW SPACE OK", flush=True)
            finally:
                command("hdiutil", "detach", str(mount))

    def test_b_rollback(self):
        for name in PHASES + ["truncated", "lost_mark", "late_write", "after_boot", "rating_only", "died"]:
            with self.subTest(name=name):
                app = self.instance(name)
                try:
                    self.assertFalse(app.update())
                finally:
                    app.stop()
                phase = {
                    "truncated": "backup", "lost_mark": "boot", "late_write": "migrate",
                    "rating_only": "migrate", "after_boot": "boot", "died": "verify",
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
            # The server that proved the new version is gone: bin/dev opens the booth.
            self.assertIsNone(app.server)
            app.stopped()
            self.assertTrue(app.archive.is_file())
            self.assertIn("20261224180000", app.versions)
            self.assertIn("20261224220000", app.versions)
            print("HEALTHY 2 tracks, 1 set, 2 markers and original database retained", flush=True)
        finally:
            app.stop()


    def test_d_committed(self):
        self.publish()
        self.blackout("commit")
        app = self.instance()
        current = app.oid(app.database)
        # The DJ opened the booth with bin/dev before repeating the command. What he did, and
        # a job still waiting, must not strand an installation that is already finished.
        app.query(app.database, """
          INSERT INTO oban_jobs(queue,worker,state,args,scheduled_at)
          VALUES ('youtube','Download','scheduled','{}', now() + interval '1 day'),
                 ('default','Beatgrid.Workers.DbBackupWorker','available','{}', now());
          UPDATE tracks SET personal_note='ontem';
        """)
        self.assertTrue(app.update())
        self.assertEqual(app.oid(app.database), current)
        self.assertEqual(app.query(app.database, "SELECT count(*) FROM tracks WHERE personal_note='ontem'"), "2")
        self.assertEqual(app.events, [])
        self.assertFalse(app.pending.exists())
        self.assertEqual(app.query(app.database, "SELECT count(*) FROM oban_jobs WHERE worker='Download'"), "1")
        with self.assertRaisesRegex(Exception, r"pendente: Download \(scheduled\)"):
            app.idle()
        app.query(app.database, "UPDATE tracks SET personal_note=NULL; DELETE FROM oban_jobs WHERE worker='Download'")
        app.idle()
        app.query(app.database, "DELETE FROM oban_jobs")
        print("REENTRY OK commit, with work done since", flush=True)

    def test_e_opened_before_the_swap(self):
        # bin/dev migrates the original database when the code is already the new one.
        old, new = self.instance().git("rev-parse", "HEAD"), self.publish()
        self.blackout("build")
        app = self.instance()
        current = app.oid(app.database)
        app.query(app.database, "UPDATE tracks SET personal_note='antes da troca'")
        self.assertIsNone(app.update())
        self.assertNotEqual(old, new)
        self.assertEqual((app.git("rev-parse", "HEAD"), app.oid(app.database)), (new, current))
        self.assertEqual(app.query(app.database, "SELECT count(*) FROM tracks WHERE personal_note='antes da troca'"), "2")
        self.assertFalse(app.pending.exists())
        app.query(app.database, "UPDATE tracks SET personal_note=NULL")
        print("REENTRY OK library used before the swap", flush=True)

    def test_f_used_after_the_outage(self):
        # The computer returns with the databases already swapped and the DJ opens
        # the booth as usual. Repeating the command must not hide that work.
        self.publish()
        app = self.instance()
        self.blackout("boot")
        current = app.oid(app.database)
        app.query(app.database, "UPDATE tracks SET personal_note='depois da queda'")
        self.assertIsNone(app.update())
        self.assertEqual(app.oid(app.database), current)
        self.assertEqual(app.query(app.database, "SELECT count(*) FROM tracks WHERE personal_note='depois da queda'"), "2")
        self.assertEqual(app.query(app.previous, "SELECT count(*) FROM tracks WHERE personal_note IS NULL"), "2")
        self.assertFalse(app.pending.exists())
        print("REENTRY OK library used after the outage", flush=True)

    def test_g_old_copies(self):
        self.publish()
        app = self.instance()
        self.assertTrue(app.update())
        # A database someone opened since is not the copy the journal describes.
        opened = [data for _, data in app.closed_runs() if data["phase"] == "committed"][-2]
        name = "beatgrid_previous_" + opened["tag"]
        offered = {found[2] for found in app.leftovers()}
        self.assertIn(name, offered)
        self.assertNotIn(app.previous, offered)
        self.assertNotIn(app.database, offered)
        app.query(name, "UPDATE tracks SET rating = 4")
        self.assertNotIn(name, {found[2] for found in app.leftovers()})
        app.query(name, "UPDATE tracks SET rating = NULL")
        kept = app.snapshot(app.database)
        with unittest.mock.patch("builtins.input", return_value="APAGAR"):
            app.clean()
        self.assertEqual(app.oid(name), "")
        self.assertEqual(app.snapshot(app.database), kept)
        self.assertNotEqual(app.oid(app.previous), "")
        self.assertEqual(app.leftovers(), [])
        print("CLEANUP OK only spare copies", flush=True)


if __name__ == "__main__":
    if sys.argv[1:2] == ["outage"]:
        instance = Blackout(Path(sys.argv[2]))
        instance.fault = sys.argv[3]
        instance.update()
        sys.exit("outage was not reached")
    unittest.main(verbosity=2, failfast=True)
