defmodule BeatgridWeb.GroupPicker do
  @moduledoc "Separate original sets from linked groups at both entry points."
  use BeatgridWeb, :html
  import BeatgridWeb.UI, only: [pad_block: 1]

  attr :active, :atom, required: true
  attr :source, :any, default: nil
  attr :return_to, :string, default: nil

  def source_nav(assigns) do
    ~H"""
    <nav id="source-nav" aria-label="Montagem" class="source-nav">
      <.link
        navigate={if @source, do: ~p"/set/#{@source.id}", else: ~p"/set"}
        aria-current={@active == :sets && "page"}
      >
        <.icon name="hero-queue-list" class="size-4" />Sets
      </.link>
      <.link
        id={if @return_to, do: "all-groups", else: "set-groups"}
        navigate={
          @active == :sets && if(@source, do: ~p"/grupos?set=#{@source.id}", else: ~p"/grupos")
        }
        patch={@active == :groups && ~p"/grupos"}
        aria-current={@active == :groups && "page"}
      >
        <.icon name="hero-squares-2x2" class="size-4" />Grupos
      </.link>
    </nav>
    <.link
      :if={@return_to}
      id="set-groups"
      navigate={@return_to}
      class="text-body font-semibold text-primary-soft hover:underline"
    >
      ← Voltar ao grupo
    </.link>
    """
  end

  attr :groups, :list, required: true
  attr :source, :any, default: nil
  attr :current, :any, default: nil
  attr :latest, :map, default: %{}
  attr :booth, :boolean, default: false

  def rows(assigns) do
    assigns = assign(assigns, :names, Enum.frequencies_by(assigns.groups, & &1.name))

    assigns =
      assign(
        assigns,
        :ordered,
        Enum.sort_by(assigns.groups, fn group ->
          cond do
            assigns.current && assigns.current.group_id == group.id -> 0
            includes?(group, assigns.source) -> 1
            true -> 2
          end
        end)
      )

    ~H"""
    <p :if={@groups == []} class="py-4 text-body-lg text-ink-secondary">
      Nenhum grupo criado. Reúna seus sets na ordem do baile.
    </p>
    <div
      :for={group <- @ordered}
      id={"group-row-#{group.id}"}
      class="flex flex-wrap items-center gap-x-4 gap-y-2 border-t border-white/10 py-3"
    >
      <div class="min-w-0 flex-auto basis-48">
        <div class="flex flex-wrap items-baseline gap-x-2">
          <.link
            :if={!@booth}
            patch={~p"/grupos/#{group.id}"}
            class="break-words min-w-0 text-body-lg font-semibold text-ink hover:text-primary-soft"
          >
            {group.name} <.icon name="hero-chevron-right" class="size-3.5 text-primary-soft" />
          </.link>
          <.link
            :if={@booth}
            href={~p"/grupos/#{group.id}"}
            target="_blank"
            rel="noopener"
            class="break-words min-w-0 text-body-lg font-semibold text-ink hover:text-primary-soft"
            title="Ver montagem em outra aba"
          >
            {group.name} ↗
          </.link>
          <span :if={includes?(group, @source)} class="font-semibold text-primary-soft">Inclui este set</span>
          <span
            :if={@current && @current.group_id == group.id}
            class="font-semibold text-primary-soft"
          >Grupo aberto</span>
        </div>
        <p class="mt-1 text-body-sm text-ink-secondary">
          {quantity(length(group.sources), "bloco")} · {quantity(group.count, "faixa")} ·
          <span class="font-mono">{duration(group.duration_ms)}{if group.pending, do: "+"}</span>
          <span :if={!group.ready} class="text-amber"> · {if group.sources == [],
            do: "Sem sets",
            else: "Confira os blocos"}</span>
          <span :if={@names[group.name] > 1} class="font-mono"> · {String.slice(
            group.id,
            -4,
            4
          )}</span>
        </p>
      </div>
      <div class="flex flex-wrap items-center gap-2">
        <button
          :if={@source && !@booth}
          id={"group-add-#{group.id}"}
          type="button"
          class="group-action"
          phx-click="add_source"
          phx-value-group={group.id}
          phx-value-source={@source.id}
          phx-disable-with="Vinculando…"
        >{if includes?(group, @source), do: "Vincular de novo", else: "Vincular"}</button>
        <.link
          :if={resume?(@latest[group.id], @current)}
          id={"group-resume-#{group.id}"}
          class="group-action"
          patch={~p"/discotecagem?set=#{@latest[group.id].id}"}
          title={"Retomar a última fila salva · #{@latest[group.id].name} · #{@latest[group.id].count} faixas"}
        >Retomar</.link>
        <button
          type="button"
          id={"group-open-#{group.id}"}
          class="group-action bg-primary-deep text-white"
          phx-click="open_group"
          phx-value-group={group.id}
          phx-disable-with="Abrindo…"
          disabled={!group.ready}
        >{if @booth, do: "Nova fila", else: "Abrir na cabine"}</button>
      </div>
    </div>
    """
  end

  defp quantity(1, label), do: "1 " <> label
  defp quantity(n, label), do: "#{n} #{label}s"
  defp includes?(_, nil), do: false
  defp includes?(group, source), do: source.id in group.sources
  defp resume?(nil, _), do: false
  defp resume?(%{id: id}, %{id: id}), do: false
  defp resume?(_, _), do: true

  def duration(ms) do
    secs = div(ms, 1000)
    "#{div(secs, 3600)}:#{pad_block(rem(div(secs, 60), 60))}:#{pad_block(rem(secs, 60))}"
  end
end
