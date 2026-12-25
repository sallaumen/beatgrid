defmodule Beatgrid.Backup.DumperCliTest do
  use ExUnit.Case, async: false

  alias Beatgrid.Backup.DumperCli

  @tag :tmp_dir
  test "passes the password separately from argv and captures pg_dump failures", %{tmp_dir: dir} do
    previous_path = System.get_env("PATH")

    on_exit(fn ->
      if previous_path,
        do: System.put_env("PATH", previous_path),
        else: System.delete_env("PATH")
    end)

    System.put_env("PATH", dir)
    executable = Path.join(dir, "pg_dump")
    dest = Path.join(dir, "backup with spaces.dump")

    File.write!(executable, """
    #!/bin/sh
    [ "$PGPASSWORD" = fixture-password ] || exit 4
    [ "$#" = 10 ] || exit 5
    [ "$1" = -Fc ] && [ "$2" = -h ] && [ "$3" = localhost ] || exit 6
    [ "$4" = -p ] && [ "$5" = 5434 ] || exit 7
    [ "$6" = -U ] && [ "$7" = fixture-user ] || exit 8
    [ "$8" = -f ] && [ "${10}" = fixture-db ] || exit 9
    printf fixture > "$9"
    """)

    File.chmod!(executable, 0o755)

    cfg = [
      hostname: "localhost",
      port: 5434,
      username: "fixture-user",
      database: "fixture-db",
      password: "fixture-password"
    ]

    validator = Path.join(dir, "pg_restore")

    File.write!(validator, """
    #!/bin/sh
    [ "$#" = 3 ] && [ "$1" = --exit-on-error ] && [ "$2" = --file=/dev/null ] && [ "$3" = "#{dest}" ] || exit 11
    exit 0
    """)

    File.chmod!(validator, 0o755)
    assert :ok = DumperCli.dump(cfg, dest)
    assert File.read!(dest) == "fixture"

    File.write!(validator, "#!/bin/sh\nprintf 'unexpected end of file' >&2; exit 1\n")
    assert {:error, {:invalid_archive, 1, "unexpected end of file"}} = DumperCli.dump(cfg, dest)

    File.write!(executable, "#!/bin/sh\nprintf failure >&2; exit 3\n")
    assert {:error, {:pg_dump_exit, 3, "failure"}} = DumperCli.dump(cfg, dest)
  end
end
