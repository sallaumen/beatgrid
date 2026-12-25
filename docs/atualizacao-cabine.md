# Atualizar a cabine com uma cópia conferida

Este roteiro é para quem roda o Beatgrid pelo código na porta 4003, em uma pasta Git na branch `main`. Quem usa o pacote do Mac na porta 4317 deve seguir [o roteiro do aplicativo](../README.md#mac).

## Na primeira vez

1. Termine a música, espere a **Fila de tarefas** esvaziar, feche as abas de reprodução e pare o servidor. No IEx, digite `System.stop()`. Deixe o PostgreSQL ligado. Reserve espaço para outro banco, a cópia e uma compilação nova. O comando calcula quanto precisa e recusa antes de mexer no código se faltar.
2. Guarde o [comando revisado](../bin/atualizar-cabine) como arquivo de texto chamado `atualizar-cabine` na pasta Downloads, fora do projeto. No Terminal, abra a pasta do Beatgrid. Execute uma vez, antes de puxar mudanças.

   ```sh
   python3 "$HOME/Downloads/atualizar-cabine"
   ```

3. Confira a versão, as telas e as migrações anunciadas. Até o fim da conferência, deixe as abas fechadas e evite editar a pasta. Só abra a Biblioteca no endereço indicado quando aparecer **Atualização concluída**. Confira os totais. Mantenha o Terminal aberto. Para encerrar, use `Ctrl+C`.

Nas próximas vezes, com o arquivo já instalado no projeto, use `python3 bin/atualizar-cabine`. É preciso ter Python 3.9 ou superior, Git, Erlang e Elixir nas versões do projeto, além de `psql`, `pg_dump` e `pg_restore` na versão do PostgreSQL local ou mais novos. Use o mesmo Terminal com que inicia o projeto.

## O que fica guardado

O comando confere a porta, conexões ao banco, tarefas pendentes e a origem Git. Uma aba pode tocar a reserva mesmo sem servidor. Só quem está na cabine pode confirmar que parou. O comando pede a palavra **PARADA**. Se houver tarefas presas, resolva-as na versão antiga antes de tentar de novo. Ele nunca força o encerramento de outra conexão.

A cópia é um arquivo `biblioteca.dump` na pasta indicada no Terminal. O comando restaura a cópia em outro banco e compara a biblioteca antes de atualizar o código. Só a cópia recebe as migrações. Uma troca de nomes no PostgreSQL preserva o banco original. Com as filas pausadas, a conferência final abre a Biblioteca, compara o JavaScript e o CSS recebidos com os que acabou de compilar, verifica o banco em uso e confere músicas, sets e marcas. A comparação inclui um resumo por tabela dos dados da aplicação. O histórico interno do Oban, a lista de migrações e a data de integridade do arquivo ficam fora desse resumo. A lista de migrações é conferida à parte. A comparação usa as tabelas e os campos que o banco original tem. Uma migração pode acrescentar outros. Se faltar uma tabela ou um campo do original, ou se um valor dele mudar, o comando recusa. Marcas são os pontos salvos em `tracks.cue_points`. O áudio fica onde estava. Guarde sua cópia da pasta de músicas em outro disco.

### O que aparece no Terminal

- **Atualização concluída**. Abra o endereço indicado, confira os totais e deixe o Terminal aberto.
- **Versão e banco anteriores mantidos**. A cabine continua parada. Abra a versão anterior ou repita o comando para tentar de novo.
- **Caiu a energia**. Com o banco ligado e a cabine parada, repita o mesmo comando externo. Ao ler **Atualização interrompida**, espere. Ele volta à versão anterior ou, se já autorizou a abertura das filas, conclui a nova.
- **O banco não respondeu**, **A porta da cabine está ocupada** ou **Há um download ou tarefa pendente**, ao repetir o comando. Resolva o que a mensagem pede e repita. Nada se perdeu.
- **A biblioteca pode ter sido usada depois da troca dos bancos**. A atualização parou no meio e a cabine foi aberta depois. O comando não desfaz nada. A versão e a biblioteca em uso ficam, e o Terminal mostra o nome do banco de antes.
- **O que mudou depois da troca dos bancos não está na biblioteca atual**. A conferência falhou e o comando voltou ao banco original. As mudanças desse intervalo continuam no banco indicado.
- **Retorno incompleto**. Não abra a cabine. Guarde os bancos, a pasta indicada e a cópia. Peça ajuda.

O registro fica em `.git/station-updates/pending.json`. Não edite o projeto durante a recuperação. A identidade do servidor e dos dois bancos protege contra uma troca indevida. Um Git com alterações incompletas ou uma identidade desconhecida exige conferência manual. O programa guarda os bancos e pastas de cada tentativa. Considere esse espaço antes de repetir. Quando um programa falha, o motivo vai para `.git/station-updates/programas.log`, que só o seu usuário lê.

## Mudanças visíveis no intervalo ensaiado

Comparação de código entre `537fd635` de 18/12 e `0ebf4c8a` de 25/12. É uma referência para quem atualiza. A revisão que está aberta na sua cabine pode ser outra. O comando lê a versão real na pasta e o destino na `main`. A lista abaixo não inclui trabalho em revisão nem equivale a um teste visual de todas as telas.

| Onde | O que procurar |
| --- | --- |
| Achar | Busca de músicas, sets e telas por `Cmd+K`, com opção de mandar uma faixa para a fila durante o set. |
| Biblioteca e player | Ondas nas linhas e no player, envio da seleção a um set, referência de mixagem por `R` e comparação de pulsos em metade ou dobro do andamento. |
| Montagem | Visão do set ao longo do tempo, prévia de mover blocos, comparação da ordem guardada e desfazer plano ou remix. |
| Cabine | Aviso de desconexão, reserva no navegador, relógio com a ordem do set, teclas na tela com `?` e Telão acompanhando a faixa no ar. A reserva depende do que o navegador já recebeu. |
| Vistoria e Retrato | Conferência antes da festa, visão da noite, cópia da lista de faixas e pôster vertical. |
| Revisão, Duplicatas e Resgate | Destaque das palavras que mudam, comparação na mesma escala de tempo e confirmação antes de mover cópias. |
| Importações e Manutenção | Aviso de playlist incompleta e mensagens de andamento ou falha dos trabalhos. |

Duas migrações nesse intervalo não desfazem a mudança com uma migração de volta. Por isso a recuperação usa o banco original.

- `20261224180000_store_text_without_a_length_limit` permite textos longos em nomes, caminhos e outros campos.
- `20261224220000_forget_when_files_were_checked` limpa a data da verificação antiga. A Vistoria precisará conferir de novo. Os resultados anteriores continuam registrados.
