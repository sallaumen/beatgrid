# A cabine por dentro

Um mapa para quem vai mexer na Discotecagem pela primeira vez. O uso, do ponto de vista de quem toca, está em [Do set à pista](performance.md).

## As três partes

| Parte | Onde vive | O que decide |
| --- | --- | --- |
| **Servidor** | `lib/beatgrid_web/live/discotecagem_live.ex` | A tela e a conversa com o navegador. Não guarda regra sobre o que toca depois. |
| **Fila** | `lib/beatgrid/booth_queue/place.ex` | Onde está a música no ar, o que toca depois dela e o que o navegador já recebeu como próxima. |
| **Motor** | `assets/js/dj/engine.js` | O som: decks, passagens, efeitos, fone. Segue tocando se o servidor cair. |

Entre o servidor e o motor fica o **console** (`assets/js/dj/console.js`): recebe ordens, chama o motor e avisa o servidor do que aconteceu. O que ele lembra do set (qual está aberto, o que já tocou, a próxima, a carga que espera um deck) mora em `assets/js/dj/set_session.js`.

## Quem manda em quê

A regra que evita quase todo defeito: cada fato tem um dono, e o outro lado só acompanha.

- **O navegador manda no que se ouve e no que a mão toca:** qual deck está no ar, o que está carregado, faders, AUTO, repetição do set, saída da sala.
- **O servidor manda no set:** a ordem, a próxima música, quais arquivos falharam, o ponto de saída que o DJ ensinou.

Ao apertar A ou clicar em AUTO, o navegador avisa o servidor com `set_auto` e muda o motor sem esperar resposta. Desligar AUTO no respiro de um fim natural pode encerrar a faixa no mesmo instante. Por isso o aviso vai antes de `track_ended`. Sem conexão, a escolha segue no relato da volta.

Cada aba lê a preferência de **Repetir set** ao abrir. Com conexão, o clique inverte o valor dessa aba, guarda a preferência quando possível e manda `set_loop`. Sem conexão, o botão não altera a escolha. Ao voltar, a aba informa o valor que manteve.

O navegador **conta** o que houve (`deck_started`, `transition_started`, `deck_error`). O servidor **responde** com uma ordem (`dj_hint` arma a próxima, `dj_load` carrega, `dj_stop` para).

## De uma música para a outra

1. Uma música começa. O navegador avisa: `deck_started`.
2. O servidor pergunta à fila o que vem depois (`Place.next`) e se o navegador precisa ouvir algo (`Place.arm`). A resposta é uma de três: **manter**, **armar** ou **limpar**.
3. O motor deixa a próxima pronta no deck livre e vigia o ponto de saída.
4. No ponto, o motor faz a passagem. O deck que entra vira o dono da pista (`takeFloor`) e o navegador avisa: `transition_started`.
5. Volta ao passo 2, agora a partir da música nova.

Num **respiro**, a música termina, a sala fica em silêncio por alguns segundos e só então a próxima entra. Esse relógio é o `assets/js/dj/rest_clock.js`.

Se o DJ carrega outra música por cima da que estava armada, a escolha dele fica enquanto a passagem for a mesma.

## Quando a conexão cai

O som não para: o motor e a música no ar estão no navegador. Ele guarda também uma **reserva**, as próximas seis passagens com o áudio já baixado (`assets/js/dj/reserve.js`, planejada por `Place.reserve`), e toca por ela enquanto o servidor não volta.

O servidor recomeça sem lembrar de nada. Na volta, o navegador manda um só relato (`console_resync`): o que está no ar, o que está armado, as escolhas do DJ. O servidor acredita nele e faz a pergunta de sempre: o que vem depois?

## O que fica para o dia seguinte

No Retrato, **Depois da festa** lê os seis registros mais recentes deste navegador.
A cada meio segundo, no relógio do Telão, a cabine consulta `programDeck()`.
Anota a mudança de deck ou faixa à frente na saída principal, com hora, título,
artista e identificador da entrada. Uma pré-escuta isolada fica fora. A leitura
não prova que as caixas estavam ligadas. Uma troca muito curta pode escapar,
especialmente se o navegador suspender a aba.

A primeira leitura guarda a fila daquele instante. Cada posição de um grupo tem
identidade própria. Uma nova cabine, outra fila de set ou uma hora sem leitura
começa outro registro. Filas com mais de 360 faixas ficam sem comparação.
O limite de 360 entradas ou passagens aparece no resumo quando ultrapassado.
As passagens vêm das medições da saída principal que deram pontos positivos ou
negativos no Placar. A hora da nota é a da medição, que pode terminar depois da troca.

`assets/js/night_log.js` conserva esses dados no navegador, sem áudio e sem
envio ao servidor. Se o navegador recusar armazenamento, a cabine segue tocando.
O botão **Apagar registro** no Retrato remove só o registro escolhido.

## Quero mudar…

| Mudança | Comece por |
| --- | --- |
| o que toca depois de uma remoção, falha, cancelamento ou reconexão | `booth_queue/place.ex` e `place_test.exs` |
| quando o AUTO sai da música | `assets/js/dj/passage_timing.js` |
| quanto dura a pausa do respiro | `assets/js/dj/rest_clock.js` |
| o que o navegador lembra do set e conta na volta da conexão | `assets/js/dj/set_session.js` |
| o que a cabine toca sem servidor | `Place.reserve` (quais) e `assets/js/dj/reserve.js` (como) |
| como uma passagem soa | a função com o nome dela em `engine.js` |
| nome, cor e família de um efeito | `assets/js/dj/fx_traits.js` |
| o ensaio de passagens (marcação) | `components/booth_rehearsal.ex` |
| um botão ou painel | o arquivo com o nome dele em `lib/beatgrid_web/components/booth_*.ex` (decks, fila, ensaio, bandeja de efeitos, Modo Viagem) ou `render` em `discotecagem_live.ex`; depois, o módulo `assets/js/dj/` que o acende |

## Como saber que nada quebrou

Dois testes tocam noites inteiras com um DJ que aperta qualquer coisa a qualquer hora. Rode-os depois de mexer em fila, reconexão ou passagem:

```sh
BOOTH_SESSIONS=100 mix test test/beatgrid_web/live/booth_sessions_test.exs
ENGINE_SESSIONS=300 node --test test/js/dj_engine_sessions.test.mjs
```

O primeiro confere se servidor e navegador concordam sobre o que está no ar e o que vem depois. O segundo confere que a sala nunca fica muda por engano e que uma música sozinha no ar toca inteira, sem resto de efeito. Quando um falha, ele mostra a semente e os últimos gestos. No CI de cada PR as noites são sempre as mesmas; de madrugada, `.github/workflows/nights.yml` toca noites inéditas.

Um terceiro, `whole_booth_test.exs`, junta servidor, console e motor de verdade na mesma noite e acha o que cai entre eles. Em cada PR, ele toca as noites 1 a 8. De madrugada, toca 100 noites novas. O próprio arquivo explica como repetir uma noite com Node e jsdom.

Nenhum deles ouve o som. Mudança de timbre, volume ou eco pede ouvido, na cabine.
