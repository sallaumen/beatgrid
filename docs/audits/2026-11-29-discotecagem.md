# Da fila ao próximo deck

A comparação partiu de `386c84c0`, com o lint completo passando. Usamos o mesmo set e as mesmas faixas antes e depois. A referência de notebook foi uma janela de 1280 × 720 CSS px com a navegação aberta. No ultrawide, medimos 2560 × 1080.

| Superfície | Responsável | Conferência |
| --- | --- | --- |
| Preparação, navegação e ondas | Composição | Selecionar o set, conferir pendências e devolver o foco com Escape. As formas de onda acompanham a largura ao recolher o menu. Um clique avança o áudio no deck escolhido e preserva a onda do outro. |
| Decks A e B | Instrumentos | Faixa ausente, carregamento lento, pronta, tocando e pausada. Reprodução por teclado nos dois decks. BPM e tempo restante ficam junto do Play. |
| Mixer e próxima faixa | Mixer | Faders de canal, pré-escuta e nível do programa reunidos. Armar a próxima faixa preserva as coordenadas dos dois Plays e do crossfader. O título da próxima faixa dá acesso ao artista e à versão. |
| Fila e biblioteca | Fontes | Carregar nos dois decks, reconhecer a faixa já tocada e a próxima, buscar e percorrer uma lista extensa pelo teclado. No notebook as duas listas têm 139 px de altura útil durante a reprodução. |
| Transições, ensaio, scratch, MIDI e fone | Bancada | Ferramentas flutuantes no notebook e embutidas entre as duas listas no ultrawide. O ensaio abre em diálogo próprio. Scratch e ensaio respeitam a preferência por movimento reduzido. |
| Modo Viagem | Monitor | Faixa atual, próxima, contagem e cinco controles visíveis. Testados AUTO desligado, adiamento, cancelamento sem transição e disparo em pausa. O feedback aparece dentro do diálogo, e Escape devolve o foco à cabine. |
| Repertório | Coordenação | O contador de lacunas usa o tom de texto legível quando a linha está selecionada. A matriz de contraste mede o resultado no navegador. |

Antes, iniciar a primeira faixa deslocava o Play em 35 px no notebook. Depois, a posição ficou estável nos dois tamanhos. No ultrawide, a cabine passou de 1568 para 2312 px de largura útil. A fila usa 956 px de altura e a biblioteca, 880 px. O documento cabe na janela e cada lista pode rolar separadamente.

Os percursos de reprodução usam arquivos reais e saída silenciada. O Modo Viagem também foi exercitado com metadados excepcionalmente longos em uma cópia renderizada. Hardware MIDI e roteamento físico de fone requerem equipamento conectado. O [inventário das demais telas](2026-11-29-notebook-workspaces.md) registra a cobertura do restante do aplicativo.
