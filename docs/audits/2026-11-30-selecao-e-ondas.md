# Seleção de faixas durante o set

A comparação usa o mesmo set de 70 faixas, os dois decks carregados e a navegação lateral aberta. A referência anterior é `c970b918`. Cada contagem considera apenas linhas inteiramente visíveis. As duas listas rolam de forma independente.

| Janela | Fila antes | Fila em Faixas | Biblioteca antes | Biblioteca em Faixas |
| --- | ---: | ---: | ---: | ---: |
| 1280 × 720 | 2 | 9 | 3 | 10 |
| 2560 × 1080 | 14 | 17 | 13 | 18 |

| Superfície | Responsável | Verificação |
| --- | --- | --- |
| Mesa e Faixas | Cabine | Alternar durante a reprodução, manter a posição do áudio nos mesmos decks, voltar com Escape e recuperar o foco. |
| Fila e biblioteca | Seleção | Escolher um set, carregar A e B, buscar com a tecla de barra, limpar a busca, conferir o estado vazio e manter a posição das listas. No ultrawide, conferir a coluna de artista. |
| Bancada e controlador | Instrumentos | Recolher a ferramenta flutuante ao abrir as fontes. Pedidos de efeitos ou transições pelo controlador retornam à Mesa. |
| Gravação inteira | Formas de onda | Conferir os dois níveis de detalhe, a posição, os marcadores, o salto pelo ponteiro e pelo teclado, a troca de disco e o estado de mídia indisponível. |

A regressão de navegação está em `test/browser/booth_source_focus.mjs`; os casos de troca de faixa durante um gesto e ajuste pelo teclado estão em `test/js/dj_record_map.test.mjs` e `test/js/dj_booth_keyboard.test.mjs`. O [inventário de telas do aplicativo](2026-11-29-notebook-workspaces.md) e a [revisão dos instrumentos da cabine](2026-11-29-discotecagem.md) registram a cobertura anterior.
