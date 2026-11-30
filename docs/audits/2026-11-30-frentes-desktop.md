# Revisão de uso das 16 rotas do Beatgrid

A referência inicial desta rodada é a `main` em `8936655d`. O cenário de trabalho é um DJ que prepara um set em notebook e abre a cabine durante a reprodução. A referência de notebook é 1280 × 720 CSS px. O ultrawide é 3440 × 1440. O inventário segue as 16 rotas LiveView de produto no roteador.

## Percurso por página

| Página | Resultado da revisão |
| --- | --- |
| Biblioteca · `/` | Limpar um filtro na lateral ou na lista vazia devolve o foco à busca. |
| Ficha · `/track/:id` | Cancelar a edição de artista pelo botão ou por Escape devolve o foco ao acionador. |
| Importações · `/importados` | A tela distingue filtros sem resultado de um acervo sem importações. A ordenação explicita importação, visualizações e publicação. Conferidos os modos online e local. |
| Repertório · `/painel` | Conferir versões leva o título e o artista à busca. O pico do histograma de andamento também está identificado na tabela. |
| Revisão · `/revisao` | A aba vazia nomeia o que terminou e oferece a próxima fila com a contagem real. Quando todas acabam, a ação leva à biblioteca. |
| Duplicatas · `/dedup` | O caminho à quarentena fica junto do resultado vazio e segue disponível na comparação de grupos. |
| Recuperação · `/resgate` | Limpar o filtro da quarentena devolve o foco à busca. |
| Gêneros · `/generos` | A contagem de faixas presentes abre a biblioteca já filtrada. A descrição tem largura de leitura limitada mesmo no ultrawide. |
| Montagem · `/set` | Recolher e reabrir a lista conserva o foco no mesmo botão. |
| Editor · `/set/:id` | Uma parada de Tab por passagem abre as 13 técnicas pelo nome. No set de 70 faixas, o notebook mostra cinco faixas inteiras, antes eram três. Uma mudança de técnica feita pelo teclado persistiu após recarga em dados de teste. |
| Sets gravados · `/sets-online` | Limpar a busca devolve o foco ao campo. Em mesa larga, a coluna de DJ permite comparar as gravações. |
| Gravação · `/sets-online/:id` | Trechos sem título mostram seu número na linha do tempo e na lista. As cinco gravações ofereceram áudio parcial HTTP 206 ao tocar de um marcador e avançar. |
| Discotecagem · `/discotecagem` | Pesquisa, transporte, efeitos e comparação de passagens foram exercitados nos dois decks. Ver ensaio abaixo. |
| Fila de tarefas · `/jobs` | Erros anteriores ficam recolhidos em tarefas concluídas. As falhas atuais exibem a causa e a ação de tentar de novo. A fixture misturou as duas situações em 57 tarefas. |
| Manutenção · `/manutencao` | Nos dois motores e nas duas larguras, os quatro grupos levaram à fila correspondente e devolveram o foco à operação de origem. A revisão confirmou a composição existente. |
| Ajustes · `/ajustes` | Salvar ganha destaque e entra na sequência de Tab quando o valor muda. Enviar um valor intacto preserva o padrão. |

## Ensaio de cabine

Com um set de 70 faixas, a troca de Mesa para Faixas e a pesquisa da próxima gravação mantiveram a reprodução do deck A. O DJ navegou pelos resultados na mesma coluna, carregou B e retornou à Mesa. A seta direita avançou um segundo no mapa da gravação e, com o foco na Mesa, alterou o crossfader em seis pontos percentuais. No seletor de set, o teclado continuou controlando o próprio seletor.

Em 1280 × 720, o ensaio com áudio encontrou dez linhas completas de biblioteca e oito de fila na vista Faixas. A Mesa apresentou três e duas respectivamente. Chromium e WebKit também executaram o percurso em 2560 × 1080 e 3440 × 1440. Os comandos MIDI foram exercitados por eventos simulados no navegador.

O [inventário anterior](2026-11-29-notebook-workspaces.md) conserva as medidas de antes da primeira reforma. A [verificação de seleção e ondas](2026-11-30-selecao-e-ondas.md) registra a rodada anterior da discotecagem.

## Efeitos e treino

O filtro de cada deck descreve o sentido do corte e desenha a resposta do controle. No ensaio com áudio, os extremos produziram um corte de agudos em 150 Hz e um corte de graves em 4 kHz. Com o filtro focado, a tecla 0 devolveu apenas aquele deck ao centro. O mixer identificou o Eco da troca, o deck de saída e o intervalo de 673 ms no ensaio. O visor indicou o fim tanto na conclusão natural quanto ao pressionar Parar. Em movimento reduzido, o texto continua disponível.

A nota avalia uma passagem de áudio. O teste reproduz o mesmo trecho com sinal controlado e mede o resultado no processador de áudio usado pela cabine. A entrada 16,5 dB mais baixa derrubou a nota de 100 para 65. Corrigir o nível devolveu a nota a 100. O silêncio produziu “Sem nota”. Em duas faixas reais com pulso incerto, a mesa mostrou a incerteza; em uma troca com Eco, mostrou pico de +0,8 dBTP e indicou reduzir os faders. A comparação entre tentativas exige a mesma técnica e o mesmo trecho. O resultado da pista aparece com Transições recolhido. A régua detalhada e a sugestão de treino ficam na bancada.

O player global continuou durante a navegação. Ao fechá-lo pelo teclado, o foco voltou ao acionador quando ele ainda estava na página, ou ao conteúdo principal depois de mudar de rota.

## Verificação integrada

- Chromium e WebKit passaram por 19 rotas e variantes em sete janelas, de 375 × 812 a 3440 × 1440. Foram 133 combinações por motor, 266 no total, com exemplos reais nas três rotas de detalhe. O teste também abriu e recolheu o painel da cabine de altura curta, com e sem reserva do player.
- Cada motor completou 41 verificações de ida e volta entre tarefas. Os testes da bancada também cobriram fontes, atalhos, mapa da faixa, controle MIDI simulado, Viagem, efeitos e leitura de passagens. O exercício de filas percorreu 12 cenários com dados isolados, incluindo cancelamento de quarentena.
- A varredura de contraste de textos elegíveis em superfícies planas analisou 1.727 ocorrências em 38 estados e registrou zero achados. A comparação de leituras e efeitos incluiu movimento reduzido e normal.
- `mix lint` passou. O ExUnit registrou 1.438 testes, zero falhas e três exclusões de integrações opcionais com librosa e mp3gain. As integrações com ffmpeg e ffprobe foram exercitadas. Passaram 679 testes JavaScript.

Os testes reproduzíveis de navegação estão em `test/browser/task_journeys.mjs` e `test/browser/booth_source_focus.mjs`. A comparação de áudio pode ser repetida com `test/browser/passage_feedback.mjs`. Os cenários que alteram seleção, técnica ou fila usam dados de teste em `test/browser/set_preparation.exs` e `test/browser/review_queues.exs`.
