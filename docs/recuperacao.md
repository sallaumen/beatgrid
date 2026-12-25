# Qual arquivo o Resgate devolve?

O caminho de uma faixa pode receber outro arquivo. A varredura atualiza
`tracks.content_sha256` para descrever o arquivo que encontrou agora. A operação
de adoção guarda separadamente o SHA-256 do arquivo que entrou. Desfazer só
devolve o arquivo se o registro da adoção, o catálogo e os bytes no disco
ainda concordam. Uma adoção antiga sem essa prova exige conferência manual.
Uma nova varredura sozinha nunca autoriza a devolução.

O recibo de cada aba identifica a operação que criou o botão. Se a faixa
voltar a ficar ausente e for reparada de novo, use o recibo mais recente.
Isso vale mesmo que o nome e os bytes sejam idênticos. Para uma cópia
já identificada na quarentena, a adoção confere também se os bytes ainda
correspondem à assinatura registrada.

## Ganho e espaço em disco

Cada aplicação de ganho registra a assinatura do original e a da versão
publicada. O Resgate confere a cópia do backup antes de usá-la. Se o arquivo
atual difere da versão produzida pelo ganho, ele vai para `_Quarantine` na
restauração. A mesma precaução vale para os ganhos antigos sem assinatura.
A operação falha se não consegue preservar esse arquivo.

A pasta `_Backups/Gain` guarda o original de cada sequência de ganhos, mesmo
depois que ele sai do limite de desfazer. Por padrão, o app mantém pelo menos
os dois passos mais recentes. Uma versão intermediária só sai quando os
registros consecutivos mostram que o app a produziu e que o ganho seguinte
a usou como entrada. Uma gravação diferente no mesmo caminho começa outra
sequência. Um arquivo trocado no próprio backup ou sem histórico suficiente
fica para conferência.

Reserve espaço para um original por sequência, além dos passos recentes.
Versões antigas sem prova, cópias em quarentena e tentativas incompletas
também podem ocupar espaço. O limite de passos não limita o tamanho total
da pasta. O painel para no primeiro passo indisponível, mesmo se o primeiro
original ainda estiver no disco.

## Revisão e atualização

A migração `20261225031000` acrescenta três campos opcionais em `operations`.
`recording_sha256` identifica os bytes publicados e `source_sha256` identifica
o backup de ganho. O banco atribui `recorded_order` na inserção. As publicações
de uma faixa usam o bloqueio da mesma linha. A sequência pode ter lacunas.
O histórico antigo fica antes das novas operações, sem inventar uma ordem
mais precisa que os dados disponíveis.

Para voltar à versão anterior do aplicativo, preserve a migração e suspenda
a aplicação e o desfazer de ganhos e adoções até retornar à versão nova.
Remover as colunas destruiria as provas registradas depois da atualização.
