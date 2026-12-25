defmodule BeatgridWeb.BoothFxSheet do
  @moduledoc """
  The booth's tray for the automatic effects: profiles, limits and the catalogue.

  Static markup. `assets/js/dj/fx_sheet.js` builds the pedals, controls and catalogue
  inside `#dj-fxsheet` from `fx_catalog.js`, and `fx_profile_panel.js` the comparison of
  profiles. A change of profile follows the playing deck.
  """
  use BeatgridWeb, :html

  @doc "The tray, hidden until the browser opens it."
  def fx_sheet(assigns) do
    ~H"""
    <section
      id="dj-fxsheet"
      aria-labelledby="dj-fxsheet-title"
      phx-update="ignore"
      hidden
      class="booth-fxsheet"
    >
      <header class="booth-fxsheet-head">
        <button
          type="button"
          role="switch"
          aria-checked="false"
          data-sheet-on
          aria-label="Auto ligado nos dois decks"
          class="booth-fxswitch"
        ></button>
        <h2 id="dj-fxsheet-title" class="booth-fxsheet-title">Efeitos automáticos</h2>
        <div class="booth-fxviews" role="tablist" aria-label="Vista da bandeja">
          <button
            type="button"
            role="tab"
            class="booth-press"
            id="dj-fxsheet-tab-perfis"
            data-sheet-tab="perfis"
            aria-selected="true"
            aria-controls="dj-fxsheet-perfis"
          >
            <.icon name="hero-squares-2x2" class="size-3.5" /> Perfis
          </button>
          <button
            type="button"
            role="tab"
            class="booth-press"
            id="dj-fxsheet-tab-efeitos"
            data-sheet-tab="efeitos"
            aria-selected="false"
            aria-controls="dj-fxsheet-efeitos"
          >
            <.icon name="hero-adjustments-vertical" class="size-3.5" /> Efeitos
          </button>
          <button
            type="button"
            role="tab"
            class="booth-press"
            id="dj-fxsheet-tab-catalogo"
            data-sheet-tab="catalogo"
            aria-selected="false"
            aria-controls="dj-fxsheet-catalogo"
          >
            <.icon name="hero-book-open" class="size-3.5" /> Catálogo
          </button>
        </div>
        <span class="booth-fxsheet-note">
          Densidade
          <strong data-profile-active class="block text-body-sm text-ink-secondary"></strong>
        </span>
        <div
          class="booth-fxseg"
          role="group"
          aria-label="Densidade do perfil atual"
          data-sheet-levels
        >
          <button type="button" data-level="baixa" aria-pressed="false">Baixa</button>
          <button type="button" data-level="media" aria-pressed="true">Média</button>
          <button type="button" data-level="alta" aria-pressed="false">Alta</button>
        </div>
        <div class="booth-fxsave">
          <span data-sheet-status role="status" aria-atomic="true"></span>
          <button
            type="button"
            data-sheet-save
            disabled
            title="Guardar os ajustes dos perfis neste navegador"
          >
            <.icon name="hero-check" class="size-4" /> Salvar
          </button>
        </div>
        <button
          type="button"
          data-sheet-close
          aria-label="Recolher a bandeja de efeitos"
          class="booth-fxsheet-close booth-press"
        >
          <.icon name="hero-chevron-down" class="size-3.5" />
        </button>
      </header>
      <div
        id="dj-fxsheet-perfis"
        role="tabpanel"
        aria-labelledby="dj-fxsheet-tab-perfis"
        data-sheet-panel="perfis"
        data-profile-desk
        class="fx-profile-desk"
      >
        <div
          class="fx-profile-choices"
          role="group"
          aria-label="Comparar com o perfil atual"
          data-profile-choices
        >
        </div>
        <section data-profile-current class="fx-profile-side" aria-label="Perfil atual"></section>
        <section
          data-profile-candidate
          class="fx-profile-side"
          aria-label="Perfil em comparação"
        >
        </section>
        <section data-score class="fx-score" aria-label="Simulação dos dois perfis" hidden>
        </section>
        <footer>
          <label title="Ao recarregar uma faixa, use a mesma sequência de sorteios para comparar os perfis">
            <input type="checkbox" id="dj-fx-repeat" /> Fixar sorteio nas próximas cargas
          </label>
          <div data-profile-set hidden>
            <button type="button" data-profile-save>Fixar perfil no set</button>
            <button type="button" data-profile-recall hidden></button>
            <button type="button" data-profile-clear hidden>Remover do set</button>
            <span role="alert" data-profile-error></span>
          </div>
          <span data-profile-status role="status"></span>
          <button
            type="button"
            data-profile-handover
            title="Voltar à comparação da troca"
            hidden
          >
            <span>Atual<strong data-profile-from></strong></span>
            <.icon name="hero-arrow-right" class="size-4" />
            <span>
              <span data-profile-when>Próxima frase segura</span><strong data-profile-to></strong>
            </span>
          </button>
          <button type="button" data-profile-cancel hidden>Cancelar troca</button>
          <button type="button" data-profile-apply></button>
        </footer>
      </div>
      <div
        hidden
        id="dj-fxsheet-efeitos"
        role="tabpanel"
        aria-labelledby="dj-fxsheet-tab-efeitos"
        data-sheet-panel="efeitos"
        class="booth-fxsheet-body"
      >
        <div class="booth-fxmix">
          <div class="booth-fxmix-heading">
            <strong>Limites do Auto</strong>
            <span class="booth-fxsheet-tuning" data-sheet-tuning hidden></span>
          </div>
          <div data-sheet-mix></div>
          <button type="button" class="booth-fxsheet-link" data-previous-medium hidden>
            Voltar à Média anterior
          </button>
          <button type="button" class="booth-fxsheet-link" data-sheet-clear hidden>
            Restaurar padrão do perfil
          </button>
        </div>
        <div class="booth-fxpedals">
          <div class="booth-fxpedal-row">
            <span class="booth-fxsheet-label">Voz</span>
            <div class="booth-fxpedal-grid" data-sheet-pedals="voz"></div>
          </div>
          <div class="booth-fxpedal-row">
            <span class="booth-fxsheet-label">Banda</span>
            <div class="booth-fxpedal-grid" data-sheet-pedals="banda"></div>
          </div>
          <div class="booth-fxsheet-rule">
            <span data-sheet-hint></span>
            <strong data-sheet-totals></strong>
          </div>
        </div>
      </div>
      <div
        id="dj-fxsheet-catalogo"
        role="tabpanel"
        aria-labelledby="dj-fxsheet-tab-catalogo"
        data-sheet-panel="catalogo"
        hidden
        class="booth-fxsheet-body booth-fxcatalog"
        tabindex="0"
      >
        <table class="booth-fxcatalog-table">
          <caption class="sr-only">
            Catálogo de efeitos: o que cada um faz, onde o Auto o põe e de onde ele vem no código
          </caption>
          <thead>
            <tr>
              <th scope="col">Efeito</th>
              <th scope="col">Camada</th>
              <th scope="col">O que faz</th>
              <th scope="col">Onde o Auto põe</th>
              <th scope="col">Teto</th>
              <th scope="col">Código</th>
            </tr>
          </thead>
          <tbody data-sheet-catalog></tbody>
        </table>
      </div>
      <div
        id="dj-fxsheet-detail"
        role="dialog"
        aria-label="Detalhes do efeito"
        data-sheet-detail
        tabindex="-1"
        hidden
        class="booth-fxdetail"
      >
      </div>
    </section>
    """
  end
end
