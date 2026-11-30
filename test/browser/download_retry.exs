# MIX_ENV=test mix run --no-start test/browser/download_retry.exs
alias Beatgrid.{BrowserFixture, Repo}
alias Beatgrid.Workers.DownloadWorker

BrowserFixture.run(fn url ->
  cases =
    for _ <- 1..4 do
      batch = Ecto.UUID.generate()

      jobs =
        for title <- ["Vem morena", "Forró no escuro"] do
          {:ok, job} =
            DownloadWorker.enqueue("https://youtu.be/#{Ecto.UUID.generate()}",
              title: title,
              batch_id: batch
            )

          job
          |> Ecto.Changeset.change(state: "discarded", errors: [%{"error" => "403"}])
          |> Repo.update!()
        end

      %{batch: batch, targets: Enum.map(jobs, & &1.id)}
    end

  {_, exit_status} =
    System.cmd("node", [Path.join(__DIR__, "download_retry.mjs"), url, Jason.encode!(cases)],
      into: IO.stream(),
      stderr_to_stdout: true
    )

  if exit_status != 0, do: raise("Download retry journey failed with status #{exit_status}")
end)
