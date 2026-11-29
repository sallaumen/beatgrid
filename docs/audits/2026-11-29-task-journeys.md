# Beatgrid — continuidade do trabalho (29/11/2026)

## Direção

Depois das rodadas de densidade, movimento e contraste, o próximo ganho está em reduzir as interrupções durante a preparação de um baile. A revisão aplicou heurísticas gerais de navegação, feedback, recuperação de busca e previsibilidade, sem importar padrões de landing page ou acrescentar um segundo sistema visual. Workflow `navigation-ux` e, nos campos de busca, `direct-interactions` (Elixir Agent Kit 1.2.2).

Base `cb1bcfbc` após #394; lint completo inicial aprovado. Revisão paralela por superfície, contrato compartilhado da ficha com responsável único. #396 e #401 também integrados de outra frente, sem alterações nos arquivos de áudio por esta frente.

## Mapa de navegação / cobertura

| Origem | Antes, observado no app | Depois | Estado que sobrevive ao retorno | Responsável / PR |
|---|---|---|---|---|
| Biblioteca | Filtros e ordem preservados; rolagem volta ao topo | Mantido (sem mudança cosmética) | Filtros e ordem canônicos, não a posição na lista | Biblioteca / revisado |
| Revisão | Ficha voltava para `/` | Voltar à revisão, aba ativa | `aba` (nomes, classificação, auditoria) | Curadoria / #397 |
| Importações online | Ficha voltava para `/` | Voltar às importações | Origem online e lote, se presente | Curadoria / #397 |
| Importações locais | Link simples para ficha (código, recibo real indisponível) | Voltar às importações locais | Origem local, lote do recibo quando disponível | Curadoria / #397 |
| Recuperação | Ficha voltava para `/`; filtros só no processo da tela | Voltar à recuperação, filtros endereçáveis | Busca e disponibilidade; voltar/avançar e recarga | Curadoria / #397 |
| Duplicatas | Link simples para ficha (código, fila real vazia) | Voltar às duplicatas | Fila; escolha do arquivo a manter continua transitória | Curadoria / #397 |
| Montagem | Já retornava ao set | Mantido; seção correta ativa na navegação | ID do set | Coordenação / #395 |
| Gravação | Ficha de segmento voltava para `/` | Voltar à gravação | ID da gravação existente; ficha de versão relacionada mantém origem | Sets / #400 |
| Discotecagem | Ficha abre em outra aba para preservar execução | Mantido | Nenhuma troca de motor ou aba na cabine | Cabine / revisado |
| Painel | Contagens de gênero e confiança sem ação | Links para os filtros exatos da Biblioteca | Gênero e confiança alta/baixa; Lacunas segue sendo ação distinta | Sistema / #399 |

A ficha aceita apenas destinos locais conhecidos, identificadores válidos e filtros específicos, preserva as rotas antigas de Biblioteca e set, e cai na Biblioteca se a gravação não existir. #395 centraliza esse contrato e a indicação de seção ativa; não expõe uma URL arbitrária de retorno. Ações de decisão, modais de confirmação, prévias ainda não salvas, expansão de grupos, rolagem e seleção em lote não passam a ser persistidas. Não se reativa uma seleção de aprovação ao retornar de outra tela.

## Busca sem resultados

- Montagem: distinguir a busca inicial de uma busca sem correspondência, indicar como buscar, limpar em um gesto e devolver foco ao campo. O navegador revelou que o LiveView preservava o texto do campo focado; o ajuste limpa o valor visual antes de restaurar o foco. Testada digitação logo após limpar, inclusive com debounce pendente.
- Cabine: estado vazio da biblioteca diferente da ausência de correspondência; atalho **Limpar**, status acessível e Enter na busca. Nenhum efeito no transporte, deck, fila ou áudio.
- Painel: links com foco visível, altura de toque deliberada e sem novas caixas. Somente métricas cujos filtros já existem são acionáveis. Exemplo real antes/depois: Forró Roots 174, confiança alta 335, confiança baixa 68. As contagens podem mudar com a biblioteca.

## Oportunidades encontradas, não implementadas às pressas

| Prioridade | Evidência observada | Próxima solução com qualidade |
|---|---|---|
| Alta | Biblioteca em 1280×720: abrir faixa em `/?bpm_min=80` a 1749 px e retornar reinicia a rolagem em 0. | Cursor por ID no resultado ordenado, consulta de posição/janela limitada, navegação para páginas anteriores e foco restaurado. A consulta atual tem limite/offset e desempate por ID; `library_ids` ignora a paginação e não tem ordem. Não carregar todas as páginas nem fingir que um ID solto resolve. |
| Alta | Ajustes: alterar LUFS digitando −12,5, trocar de grupo e retornar restaurou −10,0 sem feedback (nenhum valor foi salvo). | Preservar rascunho local por campo, indicação de alteração pendente, manter Salvar/Restaurar explícitos, lidar com valor inválido. |
| Média | Tarefa de ganho em `/jobs?worker=GainApplyWorker` abre Manutenção no grupo de áudio padrão, não Volume. | Links bidirecionais entre seção de manutenção e trabalhador correspondente; manter a navegação existente e foco no destino. |
| Média | Ficha: “Próxima faixa” é recomendação harmônica, não a próxima faixa da lista filtrada. | Avaliar navegação anterior/próxima no escopo da pesquisa, sem confundir recomendação musical, sem tocar automaticamente e sem nova barra de ferramentas. |
| Média | Avaliar uma faixa isolada requer abrir ficha ou usar seleção em lote. | Se for frequente na curadoria, aproveitar o menu de linha e a mesma ação de avaliação (0–10 e limpar). |

A primeira proposta foi investigada em profundidade e adiada para evitar uma mudança incompleta no carregamento de milhares de faixas. As outras são hipóteses de produto sustentadas por fricção real, não requisitos de implementação desta rodada.

## Reprodução da verificação

Com o servidor local existente na porta 4003 e Playwright disponível:

```sh
PLAYWRIGHT_MODULE=/caminho/para/playwright node test/browser/task_journeys.mjs
BEATGRID_BROWSER=webkit PLAYWRIGHT_MODULE=/caminho/para/playwright node test/browser/task_journeys.mjs
```

O script descobre exemplos do acervo, abre a ficha pelos links reais, confere histórico, recarga, destino e navegação ativa, testa recuperação de busca sem resultado e informa estados indisponíveis. Complementa (não substitui) `notebook_viewports.mjs`, `motion_workspaces.mjs` e `contrast_workspaces.mjs`. Casos sem dados reais são cobertos em testes com fixtures. Evidências locais em `/tmp/beatgrid-journeys-1129/` (sem inclusão de informações da coleção no git).


## Validação integrada

- Cinco PRs de implementação (#395, #397–400) mergeados após CI verde. Gate local na versão integrada `a2027779`: lint completo sem erros (incluindo Credo, Sobelow e Dialyzer), **1.304 testes Elixir aprovados, 8 exclusões já existentes**, 601 testes JS aprovados (inclui #396); após sincronizar #401, 602 testes JS aprovados.
- 42 percursos verificados no aplicativo real (21 em cada um de Chromium e WebKit, em 1280×720 e 375×812), sem estados indisponíveis na matriz de amostras. Inclui destinos de retorno, histórico/recarga, contagens de drilldown e recuperação com foco. Recibo local e duplicata pendente não tinham exemplo real nesta coleção; fixtures verificam seus links e retornos.
- Busca da cabine: quatro combinações reais (dois motores, 1280×720 e 1024×576), limpar por teclado/mouse, sem perda de foco manual nem navegação por Enter. Montagem: dois motores × duas larguras, inclusive digitação após limpar com debounce pendente. Painel: 375×812, 1280×720, 1280×800 e 2560×1080; foco de 2 px, alvo de gênero 32 px, confiança 24 px desktop / 32 px celular, e biblioteca retorna a contagem informada. Nenhuma alteração na seleção de Lacunas ao abrir a biblioteca.
- Matriz de viewport: 114 estados e dois estados extras por motor, sem transbordamento do documento desktop, amostras ausentes ou erros; movimento: cinco transições × duas preferências × dois motores; contraste: 38 estados, 1.584 amostras elegíveis, zero achados (amostragem de texto sobre fundo plano, não auditoria de acessibilidade exaustiva).
- Player global e cabine: reprodução e pausa reais com navegador silenciado, 1280×720/1024×576, dois decks carregados (apenas A tocou), crossfader por teclado 50 → 56 → retorno, documento exatamente do tamanho da janela. Hardware MIDI não testado nesta rodada.
- Sem chamadas pagas, ações de importação, exclusões/movimentos de arquivos ou alterações de preferências. A alteração local preexistente de `root.html.heex` e artefatos de outras frentes foram preservados. Sem deploy.

## Retomada da faixa, dos ajustes e das tarefas

Segunda passagem pelas três perdas de contexto reproduzidas acima, em 29 de novembro. A base inicial foi `a13173e1`. O lint inicial passou.

| Telas e responsável | Antes, em Chromium e WebKit a 1280×720 | Comportamento integrado |
|---|---|---|
| Biblioteca e ficha · Biblioteca · #432 | Abrir a 104ª faixa ordenada por BPM e voltar deixava a rolagem em zero. A faixa já não estava entre as 100 carregadas. | O histórico e o link Biblioteca recuperam os filtros, a ordem e o foco pelo ID da faixa. O banco calcula a posição na mesma ordenação da lista. O retorno inicial traz até 200 faixas, com acesso às páginas anteriores e seguintes. Se a faixa deixou de corresponder ao filtro, abre a primeira página. |
| Ajustes · Preferências · #431 | Ao alternar entre Áudio e backup e Curadoria, −12,5 LUFS voltava silenciosamente a −10,0. | Cada campo conserva seu rascunho e informa que falta salvar. Salvar, descartar ou restaurar um ajuste preserva os demais. Uma reconexão recupera o formulário. Abrir uma nova visita mostra os valores efetivos. |
| Manutenção e Fila de tarefas · Operações · #430 | A tarefa de ganho retornava à preparação de áudio. A operação de ganho não oferecia um caminho para seu histórico filtrado. | Seis tipos de tarefa têm ida e volta pelo filtro de tipo, com foco na operação de origem. O trabalhador compartilhado de enriquecimento volta ao grupo de metadados. Falhas e histórico continuam disponíveis. |

O teste de percursos acima passou a reproduzir essas três interações. Ele consulta uma coleção local e usa contextos isolados de navegador. A edição de preferências fica no formulário durante a prova. Os testes com banco de teste exercitam salvar e restaurar. Para a Biblioteca, os testes também comparam os oito critérios de ordenação em ambos os sentidos, com empates, valores ausentes e uma coleção de 302 faixas.

Uma conclusão de importação, movimentação ou desfazer em segundo plano também pode atualizar a Biblioteca aberta. A regressão usa notificações locais e verifica que a faixa, as páginas já abertas e a navegação anterior/posterior continuam disponíveis enquanto ela pertence à busca. A marca de foco usa o contorno de 2 px do projeto e desaparece quando o DJ leva o foco para outro controle.

A matriz cobriu as 16 rotas LiveView de produto e suas variantes com dados locais. Chromium e WebKit passaram em 54 percursos de navegação e em 232 estados de janela, incluindo 1024×576, 1280×720, celular e ultrawide. Os documentos de notebook couberam na janela, com rolagem interna nas listas extensas. As 20 verificações de movimento com e sem redução passaram. Em 38 estados, a amostra de contraste de texto sobre fundos planos avaliou 1.586 textos elegíveis e retornou zero achados. As seis famílias de tarefas também passaram em 36 percursos dedicados de histórico, recarga e foco. A validação de Ajustes incluiu seis combinações de navegador e largura com reconexão e descarte por teclado e ponteiro.

## Avaliar e comparar faixas da mesma busca

O ponto de partida foi a Biblioteca filtrada por BPM. No estado anterior, o menu da linha oferecia acesso à ficha e a faixas parecidas. Avaliar uma música exigia entrar na ficha ou iniciar uma seleção em lote. A ficha também não oferecia passagem direta para a faixa seguinte daquela busca.

| Tela e responsável | Percurso conferido | Resultado |
|---|---|---|
| Biblioteca · Curadoria · #437 | Abrir o menu da primeira e da última linha visível, consultar a nota, percorrer opções e fechar | A linha conserva 50 px de altura. O menu cabe acima ou abaixo do acionador, abre na nota salva e devolve o foco ao fechar. Na janela de 1280×720, o menu da última linha termina em 638 px. |
| Ficha · Curadoria · #435 | Comparar zero, nota positiva e ausência de nota na mesma escala | A escolha salva é anunciada. As setas exploram as opções e Enter ou Espaço confirma. A escala ocupa uma única parada na navegação por teclado. |
| Biblioteca e ficha · Navegação · #436 | Avançar e voltar dentro de uma busca por BPM, mantendo a seção “Nota e tags” | A faixa segue o filtro e a ordenação da Biblioteca. O link de retorno foca a faixa que está na ficha. O player permanece parado. As sugestões harmônicas ficam em “Compatíveis”. |

A verificação de bordas usou Chromium e WebKit em 375×812, 1024×576 e 1280×720, com doze combinações de linha, janela e navegador. Acionar “Sem nota” por ponteiro ficou ao alcance em todas. Uma faixa do acervo com nota 7 abriu com o foco no 7 nos dois navegadores. Os valores do acervo permaneceram intactos. Gravação, limpeza de nota e mudanças de filtro foram exercitadas com dados de teste.

Na Biblioteca e na ficha, outra aba também pode editar as notas usadas para ordenar e filtrar o acervo. A regressão abre as telas simultaneamente no banco de teste, muda uma nota e verifica a remoção da seleção e o novo destino de “Seguinte”. Outra prova atrasa o aviso da alteração e confere os IDs realmente gravados na tarefa de movimento e as notas persistidas pela ação em lote.

O inventário de 16 rotas de produto foi reconferido no router. A matriz dos dois navegadores cobriu 232 estados de janela, de 375×812 a 2560×1080, e os 66 percursos de tarefa encontraram exemplos no acervo local. As cinco transições foram verificadas com movimento normal e reduzido nos dois motores. A amostragem de contraste incluiu 38 estados.

## Colocar a faixa na posição certa

No set real de 70 faixas, passar a primeira para a posição 35 exigia 34 acionamentos de “Descer”. No mesmo notebook de 1280×720, o DJ agora abre o número da linha, digita 35 e confirma. As setas para subir, descer ou ir às extremidades continuam disponíveis.

| Tela e responsável | Antes | Conferência |
|---|---|---|
| Montagem · Sequência | O número da posição era texto. Uma mudança longa exigia repetir a ação e acompanhar a faixa na lista. | O número abre o campo com intervalo, Mover e Cancelar. Enter confirma e Escape devolve o foco. Após mover, a faixa reaparece na região visível e outra aba recebe a nova ordem. |
| Ficha e escolha de set · Navegação | Ao abrir a ficha pela Biblioteca filtrada, escolher dois sets e voltar, o último set substituía a Biblioteca como destino. A seção da ficha também se perdia. | O retorno conserva os filtros, a ordem, a faixa e a seção de origem mesmo após recarga. Uma ficha aberta pelo set A volta a A após consultar B. Um favorito direto volta à Biblioteca. |
| Montagem · Revisão de dados | Uma exclusão na Biblioteca podia mudar o número de faixas entre a leitura da sequência e a gravação. | Operações sobre a mesma sequência se coordenam no banco. Um destino que deixou de existir mostra o novo intervalo. A regressão usa duas conexões ao PostgreSQL e asserções sobre os IDs da fixture. |

As linhas da Montagem mantiveram 50 px de altura a 1280×720 e 89 px a 1024×576. O formulário aberto mede 44 px nas duas larguras. Na janela de 1024×576, abrir o controle revelou tanto “Mover” quanto “Cancelar” sem rolar a página manualmente. A verificação usou Chromium e WebKit, inclusive a 375×812.

Para repetir as gravações no navegador, com os assets do projeto compilados e Playwright disponível, execute:

```sh
MIX_ENV=test PLAYWRIGHT_MODULE=/caminho/para/playwright mix run --no-start test/browser/set_preparation.exs
```

O comando cria dois sets e 38 faixas dentro de uma transação do banco de teste. Ele confere o cancelamento, o intervalo, a gravação na posição 35, a propagação para outra aba, o retorno ao início após a recarga e a origem da ficha. Ao terminar, verifica que os sets desapareceram com a reversão da transação. Os percursos de leitura também foram conferidos no aplicativo da porta 4003.
