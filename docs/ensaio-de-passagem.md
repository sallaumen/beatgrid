# Se a próxima falhar durante a passagem

Na revisão `d1f1f4e2`, a gravação que sai ainda toca, mas a passagem fecha o canal dela mesmo depois de a próxima falhar. O servidor tenta abrir outra sobre o deck ocupado. Agora, se ainda houver essa gravação em curso, a cabine cancela as rampas e a pausa, recupera a saída e avisa o servidor da falha no mesmo evento. A próxima fica preparada para a passagem seguinte. Se houver cópia decodificada da música que entrou, ela tem prioridade.

## O que medimos

Passagem manual de 8 s, erro de mídia aos 500 ms, sem cópia decodificada, 10 s de observação. A cada 10 ms, o programa pergunta ao motor se algum deck chega à pista. Cada coluna mostra o maior intervalo sem deck, em milissegundos. O tempo no topo é a espera até a substituta estar disponível. O motor de referência foi o mesmo para as três alternativas, acionadas pelos controles públicos. O teste da implementação aciona apenas o erro.

| Passagem | Antes, 10 ms | Corte na substituta, 5 s | Fader de volta, 5 s | Cancelar, 5 s | Implementação, 5 s |
| --- | ---: | ---: | ---: | ---: | ---: |
| Crossfade | 210 | 0 | 0 | 0 | 0 |
| Fade | 170 | 3360 | 0 | 0 | 0 |
| Troca de graves | 410 | 0 | 0 | 0 | 0 |
| Filtro | 1010 | 2300 | 0 | 0 | 0 |
| Eco | 1710 | 700 | 0 | 0 | 0 |

Com a substituta disponível em 10 ou 350 ms, todas as três opções mantiveram um deck na saída. Voltar o fader esperou os 600 ms que o motor dá ao gesto do DJ antes de cancelar. Cancelar de imediato liberou o deck para a substituta na primeira tentativa nas 15 combinações. O corte descarta o resto da música que ainda toca e depende da velocidade da substituta.

## Como reproduzir

Na raiz do projeto, com Node 22 e o histórico Git disponível, use uma pasta temporária vazia. O último comando grava um arquivo novo e recusa sobrescrever uma amostra existente.

```sh
dir=$(mktemp -d)
git archive d1f1f4e2 assets/js test/js | tar -xf - -C "$dir"
cp test/js/handoff_candidates.test.mjs "$dir/test/js/"
HANDOFF_BASELINE=1 HANDOFF_TRACE="$dir" node --test "$dir/test/js/handoff_candidates.test.mjs"
HANDOFF_TRACE="$dir" node --test test/js/handoff_candidates.test.mjs
node --test test/js/incoming_loss.test.mjs
node test/audio/handoff_sample.mjs "$dir"
printf '%s\n' "$dir/eco-antes-depois.wav"
```

Ouça em volume baixo. O primeiro trecho de 10 s mostra o controle. Após 1 s de pausa vem o resultado novo. Em cada trecho a passagem começa em 1 s e o erro ocorre em 1,5 s. Aplicamos o ganho medido no caminho direto a um sinal de teste sintético. No eco, esse caminho ficou abaixo de 1% por 3,57 s antes e por 0 ms depois. A cauda do efeito, os filtros, a acústica e a resposta do dispositivo ficam fora da simulação. O intervalo de 1,71 s mede a rota de programa, com outro limiar. Não há medição de silêncio acústico.

## Antes de aprovar

Confira nos dois sentidos se a posição manual do fader é respeitada, a música que sai continua no ponto em que estava e a faixa seguinte fica pronta uma vez só. Repita em AUTO, com e sem conexão. Se o deck anterior já acabou, foi substituído ou está preso pela mão, a cabine conserva o tratamento normal de erro. Uma falha perto do final pode deixar pouco tempo até o próximo corte. Esses casos precisam de escuta em equipamento real.
