defmodule BeatgridWeb.Navigation do
  @moduledoc "Task-based destinations shared by the expanded, compact and mobile menus."
  use BeatgridWeb, :html

  alias Beatgrid.Library.Health

  attr :active, :atom, required: true
  attr :blocked, :integer, default: nil

  slot :arrival

  def menu(assigns) do
    assigns = assign(assigns, blocked: assigns.blocked || blocked_count())

    ~H"""
    <nav
      id="app-navigation"
      phx-hook=".NavigationMenu"
      aria-label="Navegação principal"
      class="group/nav flex w-full shrink-0 flex-col border-b border-white/6 bg-rail px-3 py-1 md:sticky md:top-0 md:h-dvh md:w-[216px] md:gap-3 md:border-r md:border-b-0 md:pt-4 md:pb-20 md:nav-collapsed:w-[88px] md:nav-collapsed:px-2"
    >
      <div class="flex items-center gap-2 px-1 md:nav-collapsed:justify-center md:nav-collapsed:px-0">
        <button
          id="guide-open"
          type="button"
          title="O que mudou"
          aria-label="O que mudou no Beatgrid"
          aria-controls="whats-new"
          class="flex min-h-11 min-w-0 flex-1 items-center gap-1.5 text-left md:nav-collapsed:justify-center"
        >
          <img src="/images/logo.svg" alt="" width="36" height="36" class="size-6 shrink-0 md:size-8" />
          <span class="md:nav-collapsed:hidden">
            <span class="block text-[15px] font-semibold tracking-tight">Beatgrid</span>
            <span class="block text-body-sm whitespace-nowrap text-ink-muted">O que mudou</span>
          </span>
        </button>
        <span id="guide-status" role="status" phx-update="ignore"></span>
        <button
          id="mobile-nav-toggle"
          type="button"
          aria-expanded="false"
          aria-controls="app-destinations"
          class="booth-feedback booth-press flex min-h-11 items-center gap-2 rounded-md px-2 text-body font-medium text-ink-secondary hover:bg-white/5 md:hidden"
        >
          <span class="hero-bars-3 size-4" aria-hidden="true" /> Menu
        </button>
        <button
          type="button"
          data-find-open
          aria-label="Achar música, set ou tela"
          aria-keyshortcuts="Meta+K Control+K"
          title="Achar música, set ou tela (⌘K)"
          class="booth-feedback booth-press flex size-11 shrink-0 items-center justify-center rounded-md text-ink-muted hover:bg-white/5 hover:text-ink md:size-7 md:nav-collapsed:hidden"
        >
          <span class="hero-magnifying-glass size-4" aria-hidden="true" />
        </button>
        <button
          type="button"
          data-nav-toggle
          aria-label="Recolher menu lateral"
          class="hidden size-7 shrink-0 md:flex items-center justify-center rounded-md text-ink-faint booth-feedback booth-press hover:bg-white/5 hover:text-ink md:nav-collapsed:hidden"
        >
          <span class="hero-chevron-double-left size-4" aria-hidden="true" />
        </button>
      </div>

      <button
        type="button"
        data-nav-toggle
        aria-label="Expandir menu lateral"
        class="mx-auto hidden size-7 items-center justify-center rounded-md text-ink-faint booth-feedback booth-press hover:bg-white/5 hover:text-ink md:nav-collapsed:flex"
      >
        <span class="hero-chevron-double-right size-4" aria-hidden="true" />
      </button>

      <div
        id="app-destinations"
        class="hidden max-h-[55dvh] grid-cols-2 gap-3 overflow-y-auto border-t border-white/6 py-2 group-has-[[aria-expanded=true]]/nav:grid md:flex md:min-h-0 md:max-h-none md:flex-col md:gap-3 md:overflow-y-auto md:border-0 md:py-0"
      >
        <div
          :for={section <- sections()}
          role="group"
          aria-label={section.title}
          class="flex min-w-0 flex-col gap-0.5"
        >
          <p class="px-2 pb-0.5 text-[10px] font-semibold uppercase tracking-[0.14em] text-ink-faint md:nav-collapsed:hidden">
            {section.title}
          </p>
          <div
            class="mx-auto my-1 hidden h-px w-7 rounded-full bg-white/8 md:nav-collapsed:block"
            aria-hidden="true"
          />
          <.nav_item
            :for={item <- section.items}
            item={item}
            active={@active == item.key}
            picker={if @active == :discotecagem && item.key == :groups, do: "dj-groups"}
            count={if item.key == :resgate, do: @blocked, else: 0}
          />
        </div>
      </div>
      {render_slot(@arrival)}
      <script :type={Phoenix.LiveView.ColocatedHook} name=".NavigationMenu">
        import NavigationMenu from "@/js/navigation.js"
        export default NavigationMenu
      </script>
    </nav>
    """
  end

  @doc """
  Present tracks that will not play, for the Recuperação counter. A track both
  missing and flagged corrupt counts twice: `Health.counts/0` counts problems.
  """
  @spec blocked_count() :: non_neg_integer()
  defdelegate blocked_count(), to: Health

  @doc "Every destination of the menu, in its order."
  @spec destinations() :: [map()]
  def destinations, do: Enum.flat_map(sections(), & &1.items)

  defp sections do
    [
      %{
        title: "Coleção",
        items: [
          %{
            key: :biblioteca,
            label: "Biblioteca",
            short: "Biblioteca",
            icon: "hero-musical-note",
            href: ~p"/"
          },
          %{
            key: :importados,
            label: "Importações",
            short: "Importar",
            icon: "hero-arrow-down-tray",
            href: ~p"/importados"
          },
          %{
            key: :painel,
            label: "Repertório",
            short: "Repertório",
            icon: "hero-chart-bar",
            href: ~p"/painel"
          }
        ]
      },
      %{
        title: "Curadoria",
        items: [
          %{
            key: :revisao,
            label: "Revisão de sugestões",
            short: "Revisão",
            icon: "hero-clipboard-document-check",
            href: ~p"/revisao"
          },
          %{
            key: :dedup,
            label: "Duplicatas",
            short: "Duplicatas",
            icon: "hero-document-duplicate",
            href: ~p"/dedup"
          },
          %{
            key: :generos,
            label: "Gêneros",
            short: "Gêneros",
            icon: "hero-tag",
            href: ~p"/generos"
          },
          %{
            key: :resgate,
            label: "Recuperação de arquivos",
            short: "Recuperação",
            icon: "hero-lifebuoy",
            href: ~p"/resgate"
          }
        ]
      },
      %{
        title: "Sets e palco",
        items: [
          %{
            key: :sets,
            label: "Montagem de sets",
            short: "Montagem",
            icon: "hero-queue-list",
            href: ~p"/set"
          },
          %{
            key: :groups,
            label: "Grupos de sets",
            short: "Grupos",
            icon: "hero-squares-2x2",
            href: ~p"/grupos"
          },
          %{
            key: :mixes,
            label: "Sets gravados",
            short: "Gravados",
            icon: "hero-rectangle-stack",
            href: ~p"/sets-online"
          },
          %{
            key: :vistoria,
            label: "Vistoria",
            short: "Vistoria",
            icon: "hero-shield-check",
            href: ~p"/vistoria"
          },
          %{
            key: :discotecagem,
            label: "Discotecagem",
            short: "Decks",
            icon: "hero-adjustments-vertical",
            href: ~p"/discotecagem"
          }
        ]
      },
      %{
        title: "Sistema",
        items: [
          %{
            key: :jobs,
            label: "Fila de tarefas",
            short: "Fila",
            icon: "hero-clock",
            href: ~p"/jobs"
          },
          %{
            key: :manutencao,
            label: "Manutenção",
            short: "Manutenção",
            icon: "hero-wrench-screwdriver",
            href: ~p"/manutencao"
          },
          %{
            key: :ajustes,
            label: "Ajustes",
            short: "Ajustes",
            icon: "hero-cog-6-tooth",
            href: ~p"/ajustes"
          }
        ]
      }
    ]
  end

  attr :item, :map, required: true
  attr :active, :boolean, default: false
  attr :count, :integer, default: 0
  attr :picker, :string, default: nil

  defp nav_item(assigns) do
    ~H"""
    <.link
      navigate={if !@picker, do: @item.href}
      href={@picker && @item.href}
      target={@picker && "_blank"}
      rel={@picker && "noopener"}
      data-picker={@picker}
      title={if @picker, do: "Escolher grupo na cabine", else: @item.label}
      aria-label={if @count > 0, do: "#{@item.label}: #{@count} não toca(m)", else: @item.label}
      aria-current={@active && "page"}
      class={[
        "booth-nav-item relative flex min-h-11 items-center gap-3 md:min-h-0 rounded-lg px-2.5 py-2 booth-feedback",
        "md:nav-collapsed:flex-col md:nav-collapsed:gap-0.5 md:nav-collapsed:px-0.5 md:nav-collapsed:py-1.5",
        @active &&
          "bg-primary/12 text-primary before:absolute before:inset-y-2 before:left-0 before:w-[3px] before:rounded-r-full before:bg-primary",
        !@active && "text-ink-muted hover:bg-white/5 hover:text-ink"
      ]}
    >
      <span class={[@item.icon, "size-5 shrink-0"]} aria-hidden="true" />
      <span class={[
        "min-w-0 text-body-lg leading-tight tracking-tight md:nav-collapsed:hidden",
        if(@active, do: "font-semibold", else: "font-medium")
      ]}>
        {@item.label}
      </span>
      <span
        :if={@count > 0}
        data-nav-count={@item.key}
        class="bg-token-chip ms-auto rounded-full px-1.5 font-mono text-caption font-semibold tabular-nums md:nav-collapsed:absolute md:nav-collapsed:end-1 md:nav-collapsed:top-1"
        style="--c:var(--color-coral)"
      >
        {@count}
      </span>
      <span class="hidden text-caption font-medium leading-tight md:nav-collapsed:block">
        {@item.short}
      </span>
    </.link>
    """
  end
end
