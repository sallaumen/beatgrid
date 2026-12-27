defmodule BeatgridWeb.WhatsNew do
  @moduledoc "A release sheet for returning DJs. No URL, query or playback of its own."
  use BeatgridWeb, :html

  def sheet(assigns) do
    ~H"""
    <aside
      id="whats-new"
      phx-hook="WhatsNew"
      phx-update="ignore"
      aria-labelledby="guide-title"
      hidden
    >
      <header>
        <div>
          <h2 id="guide-title">O que mudou</h2>
          <p>Desde 18 de dezembro</p>
        </div>
        <button id="guide-close" type="button" aria-label="Fechar O que mudou">
          Fechar <kbd>Esc</kbd>
        </button>
      </header>
      <section>
        <h3>Biblioteca</h3>
        <ul>
          <li>
            <div>
              <button type="button" data-find-open>Achar</button>
              <p>Digite parte do nome de uma música, set ou tela.</p>
            </div>
            <kbd>⌘K ou Ctrl K</kbd>
          </li>
          <li>
            <div>
              <.link navigate={~p"/"}>Prévia da faixa</.link>
              <p>
                J ou K muda de linha. Espaço toca a prévia. Na mesma faixa, as setas recuam ou avançam 10 s.
              </p>
            </div>
            <kbd>← →</kbd>
          </li>
          <li>
            <div>
              <.link navigate={~p"/?view=mix"}>Mixagem</.link>
              <p>
                R fixa uma faixa com BPM. Escolha outra com J ou K e ouça a emenda com P.
              </p>
            </div>
            <kbd>R · P</kbd>
          </li>
        </ul>
      </section>
      <section>
        <h3><.link navigate={~p"/set"}>Montagem de sets</.link></h3>
        <ul>
          <li>
            <div>
              <strong>Ir direto à faixa</strong>
              <p>Para ir à 12ª faixa do set, digite 12 e confirme.</p>
            </div>
            <kbd>12 Enter</kbd>
          </li>
          <li>
            <div>
              <strong>Levar</strong>
              <p>M pega a faixa. Suba ou desça até o destino. Enter move e Esc cancela.</p>
            </div>
            <kbd>M · ↑ ou ↓</kbd>
          </li>
        </ul>
      </section>
      <section>
        <h3><.link navigate={~p"/discotecagem"}>Discotecagem</.link></h3>
        <ul>
          <li>
            <div>
              <strong>Teclas da cabine</strong>
              <p>Mostre ou esconda os atalhos sobre os controles.</p>
            </div>
            <kbd>?</kbd>
          </li>
          <li>
            <div>
              <strong>A noite inteira</strong>
              <p>No computador, M abre o mapa. J e K percorrem a fila.</p>
            </div>
            <kbd>M · J K</kbd>
          </li>
          <li>
            <div>
              <strong>Sem próxima armada</strong>
              <p>
                O número só carrega a sugestão. Espere o foco em Corte. Enter faz a troca seca.
              </p>
            </div>
            <kbd>1, 2 ou 3</kbd>
          </li>
        </ul>
      </section>
      <section>
        <h3><.link navigate={~p"/grupos"}>Grupos de sets</.link> Retrato</h3>
        <ul>
          <li>
            <div>
              <strong>Trocas</strong>
              <p>Passe de uma troca à outra. Enter mostra a faixa que entra no Retrato.</p>
            </div>
            <kbd>↑ ↓</kbd>
          </li>
          <li>
            <div>
              <strong>Story</strong>
              <p>
                As setas mudam de página. Para localizar uma faixa, use “Buscar pela hora prevista”.
              </p>
            </div>
            <kbd>← →</kbd>
          </li>
        </ul>
      </section>
    </aside>
    """
  end
end
