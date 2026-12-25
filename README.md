# Beatgrid

[![CI](https://github.com/sallaumen/beatgrid/actions/workflows/ci.yml/badge.svg)](https://github.com/sallaumen/beatgrid/actions/workflows/ci.yml)
[![Licença: MIT](https://img.shields.io/badge/licen%C3%A7a-MIT-blue.svg)](LICENSE)
[![Elixir](https://img.shields.io/badge/Elixir-1.19-4e2a8e.svg)](https://elixir-lang.org)

**[English version](README.en.md)**

Gerenciador de biblioteca para DJ, feito em Elixir + Phoenix LiveView. Nasceu
para organizar uma coleção de forró e MPB: escaneia os arquivos de música do
disco, remove duplicatas, organiza em pastas por gênero, enriquece com
metadados (BPM, tom, energia), monta sets com arco de energia e transições, e
toca tudo num player com crossfade.

O **sistema de arquivos é a fonte da verdade**: mover uma faixa no app move o
arquivo no disco (com desfazer). O banco é só uma camada de conhecimento sobre
os arquivos — a música nunca vive neste repositório.

## Mac

**[Baixar Beatgrid para Mac](https://github.com/sallaumen/beatgrid/releases/latest/download/Beatgrid-Mac.zip)** · macOS 15 Sequoia ou mais recente, chip Apple ou Intel. Confira no **menu Apple → Sobre Este Mac**. É o mesmo arquivo para os dois.

### Primeira vez

1. Clique no link acima. Se estiver na página de [versões oficiais](https://github.com/sallaumen/beatgrid/releases/latest), escolha só **Beatgrid-Mac.zip**. Você pode pular o cadastro no GitHub. A instalação dispensa Terminal, Docker e cartão.
2. Abra **Downloads** no Finder. Se ainda aparecer um ZIP, dê dois cliques nele. Arraste **Beatgrid** para **Aplicativos** e abra por lá.
3. Confirme **Instalar**. Mantenha a internet ligada por alguns minutos. O app identifica o chip e baixa as ferramentas de áudio e o banco local. Acompanhe o texto ao lado da onda na barra de menus, no topo da tela.
4. Quando a **Biblioteca** abrir no navegador, tudo pronto. Para voltar outro dia, abra **Aplicativos → Beatgrid**. Se fechou só a aba, escolha **Beatgrid → Abrir Beatgrid** no topo da tela.

**Se o Mac bloquear a abertura**, confira se o ZIP veio de `github.com/sallaumen/beatgrid`. O app ainda não tem notarização da Apple. Se confiar nessa origem e o aviso for sobre desenvolvedor não identificado, siga o [guia da Apple](https://support.apple.com/pt-br/102445) em **Ajustes do Sistema → Privacidade e Segurança → Abrir Mesmo Assim**. Se o aviso indicar arquivo danificado ou malware, pare. Mantenha a proteção do Mac ligada.

### Ouvir a primeira música sem criar contas

1. Comece com uma pasta pequena de MP3s que você possa usar. No menu **Beatgrid → Importar pasta…**, escolha a pasta e clique em **Copiar caminho**.
2. Na página que abrir, cole com **⌘V** em **Caminho da pasta ou arquivo**. Deixe **Refinar títulos com IA** e **Resolver no Soundcharts depois** desmarcados. Clique em **Pré-visualizar caminho**.
3. Confira os títulos e a quantidade no botão **Importar** antes de clicar nele. Aguarde o resultado do lote. O app guarda as cópias em **Música → Beatgrid** e mantém os originais. Use **Mostrar biblioteca** para ver as cópias.
4. Volte à **Biblioteca** e clique na capa de uma faixa para ouvir. Organizar a faixa no app pode mover a cópia dentro da biblioteca.

### Montar o primeiro set

1. Na **Biblioteca**, marque os quadrados à esquerda de duas ou três faixas. Elas entram no set na ordem da lista, mesmo que você marque a última primeiro.
2. Em **Pôr no set…**, escolha **Novo set** e clique em **Pôr**. A montagem abre com a seleção. Preencha **Nome do set** e pressione Enter.
3. Confira a sequência. Para ouvir a sequência no player, use **Ouvir faixas inteiras**. Para ensaiar com os dois decks, escolha **Abrir na cabine**.
4. Na cabine, clique em **Conferir** para ver se os arquivos estão disponíveis e quais análises faltam. Confira a saída e o volume antes de clicar em **Tocar set do início** (**Do início** em janela estreita).

### Atualizar quando você decidir

Termine o set e aguarde a **Fila de tarefas** esvaziar. Clique em **Beatgrid → Verificar atualizações…**. Confira as versões e escolha **Atualizar agora** ou **Cancelar**. Depois da instalação inicial, abrir o app não consulta o GitHub. Só a confirmação baixa a nova versão e reinicia o servidor. O app guarda uma cópia do banco antes de migrar. Para se proteger se o disco falhar, guarde a biblioteca inteira em outro disco.

**Cópia antes da festa.** Em **Manutenção → Backup da curadoria**, clique em **Fazer backup agora** e confira se a nova cópia apareceu. O arquivo em `_Backups/DB` guarda os dados da curadoria. As gravações ficam nas pastas de música. Com a fila vazia e o app fechado, copie a pasta inteira da biblioteca para outro disco, incluindo `_Backups`. Preserve os nomes e as subpastas.

**Se perder o disco.** Recupere a pasta completa em um destino vazio. Antes de voltar a importar ou reorganizar, restaure a curadoria correspondente em um banco vazio e confira faixas avulsas, ordem dos sets e marcadores. Peça ajuda se não tiver certeza de qual banco vai receber os dados. O comando de restauração substitui dados.

- **Sem internet** você pode reabrir a instalação existente e tocar arquivos locais. Se o primeiro download falhar, reconecte e use **Tentar abrir novamente**.
- **Para sair**, escolha **Encerrar Beatgrid**. Fechar o navegador deixa o serviço ligado. Se a aba não abrir, use **Abrir Beatgrid** ou [abra a biblioteca local](http://localhost:4317/).
- **Se o erro persistir**, use **Mostrar diagnóstico**. Guarde o texto do erro e a versão do menu. Não envie a pasta inteira, chaves ou dados pessoais. O banco e as preferências ficam em `~/.beatgrid-mac`. Preserve essa pasta ao reinstalar.

## Contas opcionais e modo offline

| Quero… | O que preciso | Sem essa conexão |
| --- | --- | --- |
| Importar arquivos locais, organizar, criar sets e tocar | Beatgrid instalado e arquivos no Mac | Funciona offline, inclusive a análise local de BPM, tom, volume e marcadores. |
| Abrir links do Spotify e do YouTube | Internet e conteúdo público disponível. O pacote inclui yt-dlp. | Sem novas consultas ou downloads. O Spotify fornece a lista pública. Você escolhe o áudio no YouTube. Links privados ou bloqueados podem falhar. |
| Completar metadados pelo Soundcharts | Internet, App ID e API Key compatíveis. As consultas usam cota. | Ficam disponíveis as tags do arquivo, a análise local e os dados já salvos. |
| Identificar uma música em um set gravado | Internet e token AudD. Ao confirmar, um trecho de até 20 segundos é enviado e pode haver cobrança. | Ainda dá para trabalhar com o set e fazer recortes. A identificação por AudD fica indisponível. |
| Refinar títulos e sugerir classificações com IA | Internet e [Claude Code](https://code.claude.com/docs/en/quickstart) instalado e conectado à sua conta. Pode haver custo. | Continue com edição e classificação manuais. |
| Gerar letras sincronizadas | Ferramenta local whisper.cpp e modelo baixado à parte. | Sem o modelo não há nova transcrição. Letras já salvas continuam disponíveis. |

**Para conectar uma conta**, abra **Beatgrid → Configurar contas…**. Preencha só o serviço desejado. Uma chave de API é um código de acesso pessoal. Nunca cole a senha da conta, publique as chaves ou mande capturas delas.

- **Soundcharts** — consulte o [acesso à API](https://developers.soundcharts.com/api/getting-started). O Beatgrid usa o par legado **App ID** e **API Key**. Se o painel oferecer só um token de acesso, peça ao provedor o par compatível ou pule esta etapa.
- **AudD** — entre no [painel do AudD](https://dashboard.audd.io/), confira a tarifa e copie o **API Token**. A identificação é solicitada em **Sets gravados**.
- Clique em **Salvar**. Depois de terminar o set, escolha **Encerrar Beatgrid** e abra o app de novo. Salvar não testa as credenciais nem consome cota. Os códigos ficam em texto simples no arquivo privado `~/.beatgrid-mac/.env`. Para desconectar, apague os campos, salve e reabra.
- **Claude e letras** são avançados e não vêm no pacote. Para IA, siga o guia do Claude Code, abra o Terminal, execute `claude` e faça login no mesmo usuário do Mac. Para letras, instale `whisper-cli` e indique o caminho absoluto do modelo em `BEATGRID_WHISPER_MODEL` no arquivo `.env`. Reinicie o Beatgrid após a configuração.

### Pedidos durante o set

Em **Importações → YouTube e Spotify**, confirme a faixa do YouTube. O pedido individual tem preferência sobre downloads de playlists em espera. Você pode carregar o arquivo assim que chegar. A conferência do áudio, a medição de volume, o ganho com backup quando necessário, o BPM, o tom, a letra e os marcadores continuam em segundo plano, inclusive para lotes. A cabine recebe o andamento e a letra sem reiniciar a faixa. A transcrição local processa uma gravação por vez. Acompanhe as etapas em **Fila de tarefas** antes de contar com os efeitos automáticos.

## Onde fazer cada tarefa

O [guia do set à pista](docs/performance.md) acompanha a montagem da playlist, a revisão de palavras cantadas e a execução dos efeitos na cabine do Mac.

Na Discotecagem, abra o nome ao lado de **FX Auto** para [comparar perfis de DJ](docs/performance.md#comparar-perfis-na-cabine), repetir o sorteio por faixa ou guardar o perfil preferido do set.

| Área do menu | Página | O que você faz ali |
| --- | --- | --- |
| Coleção | Biblioteca | Buscar e ouvir faixas, ver a onda de cada gravação na mesma régua de tempo e clicar nela para ouvir dali, filtrar por BPM ou tom e organizar várias de uma vez. Em **Mixagem**, a tecla `R` mostra o que casa com uma música: até onde vai o pitch e se o tom combina. Abra uma faixa para editar seus dados, notas, marcadores e Selo Ouro. |
| Coleção | Importações | Em **YouTube e Spotify**, cole uma música ou playlist, ouça as versões e confirme as faixas para baixar. O lote mostra a espera e a importação. Em **Pasta ou arquivo**, revisar os arquivos locais e confirmar a cópia. |
| Coleção | Repertório | Ver a distribuição da coleção e buscar sugestões por pasta. Uma sugestão escolhida abre a conferência em Importações. |
| Curadoria | Revisão de sugestões | Aprovar, corrigir ou rejeitar propostas de nome e classificação. Consultar e desfazer lotes aplicados. |
| Curadoria | Duplicatas · Gêneros · Recuperação de arquivos | Comparar cópias em Duplicatas, administrar as pastas de gênero em Gêneros e recuperar áudio danificado ou em quarentena em Recuperação de arquivos. |
| Sets e palco | Montagem de sets | Em **Editar set**, ajustar a ordem, duplicar o set ou mesclar dois em uma nova sequência de trios. No computador, a fita ao lado da lista mostra a onda de cada música na posição do BPM: um degrau é um salto de andamento. `↑` e `↓` andam pelas músicas, digitar um número vai à faixa e `Alt` com as setas muda a ordem. A página também permite planejar por duração, ouvir e exportar M3U. **Abrir na cabine** leva o set selecionado para os decks. |
| Sets e palco | Retrato da noite | Em **Retrato**, no set ou no grupo, ver a noite inteira desenhada com a onda de cada gravação, tocar de qualquer ponto, salvar o pôster para o feed ou para o story, ou copiar a lista das músicas. **Telão** mostra a música no ar em letras para o salão: abra o retrato noutra janela, leve ao projetor e toque na cabine. |
| Sets e palco | [Grupos de sets](docs/performance.md#grupos-de-sets) | Use **Escolher grupo** no set para vincular os originais e organizar blocos. Na cabine, **Grupos** abre uma **Nova fila** independente ou permite **Retomar** a última fila salva. Ambas aceitam repetições. |
| Sets e palco | Sets gravados | Estudar uma gravação longa, identificar trechos e abrir a faixa criada por um recorte. O reconhecimento pago com AudD pede confirmação. |
| Sets e palco | Vistoria | Antes da festa, conferir em cerca de um minuto se a noite está segura: os arquivos do set abertos até o fim, o preparo das faixas, o disco, os programas que baixam pedidos, o backup e um teste de som que só o seu ouvido confirma. A internet não é testada. |
| Sets e palco | Discotecagem | Mixar nos dois decks com vinil, scratch, efeitos, transições, fones e MIDI. Na vista **Faixas**, escolha a próxima gravação com o transporte à mão. A tecla `/` abre a busca e `T` começa o set. |
| Em qualquer tela | Achar | `⌘K` ou `Ctrl+K`: digite parte do nome e use só as setas e `Enter` para ouvir uma música, pô-la num set no lugar onde casa melhor, abrir um set ou levá-lo para a cabine. Com a cabine aberta, a música achada pode tocar em seguida. |
| Sistema | Fila de tarefas | Filtrar downloads, importações e análises por tipo e estado, inspecionar erros e repetir uma tentativa. |
| Sistema | Manutenção | Analisar a biblioteca, medir volume, aplicar ou desfazer ganho em lote, preparar marcadores, enriquecer metadados e gerar backups da curadoria. |
| Sistema | Ajustes | Alterar preferências de sets, discotecagem, áudio, backup e curadoria. |

## O que ele faz

- **Organiza de verdade**: dedup por conteúdo, pastas por gênero, quarentena
  reversível — nunca deleta um arquivo.
- **Metadados por todos os lados**: tags ID3 (ffprobe), API do Soundcharts
  (BPM/tom/energia), análise local com librosa (independente de API) e
  classificação de gênero por IA — tudo vira sugestão revisável antes de tocar
  no disco.
- **Sets dignos de DJ**: planejador com arco de energia (abertura → picos e
  respiros → queda), faixas raras nos auges, transições automáticas
  (corte/fade/crossfade) baseadas em marcadores de entrada/saída detectados por
  análise de áudio, e player com crossfade de dois decks.
- O **ajuste de volume** mede cada faixa em LUFS e guarda uma cópia antes de
  aplicar o ganho. Com `mp3gain`, o ajuste do MP3 dispensa recodificação.
  Sem essa ferramenta, o ffmpeg recodifica o MP3 com perda. Para voltar ao
  arquivo anterior, desfaça o ajuste em **Manutenção**.
- **Importações** permite conferir os títulos e selecionar as faixas antes de baixar.
  Um link de vídeo com rádio abre só o vídeo. Para escolher músicas de uma playlist,
  cole o link da própria lista. A fila mostra o estado de cada download e permite tentar de novo.
- **Playlists públicas do Spotify** servem de repertório. A tela lê as faixas da prévia
  pública, indica coincidências de artista e título na biblioteca e busca versões no YouTube.
  A prévia traz até 100 faixas e a tela avisa quando ela pode estar cortada.
  O DJ escolhe o vídeo antes de baixar. A disponibilidade do áudio depende do YouTube.
- Toda mudança de disco passa por **propor → revisar → aplicar → desfazer**,
  registrada num log de operações.

## Rodar a partir do código-fonte (desenvolvimento)

Se você só quer tocar no Mac, siga a [instalação pelo Finder](#mac). Para trabalhar com o código, instale o Git e abra o Terminal. Se já tem uma cópia do projeto, entre na pasta dela e pule estes dois comandos.

```sh
git clone https://github.com/sallaumen/beatgrid.git
cd beatgrid
```

### Requisitos

Use as versões de Elixir e Erlang do arquivo `.tool-versions`. Deixe o Docker com Compose ativo e confira se `ffmpeg -version` e `ffprobe -version` funcionam no Terminal. As contas de serviços externos são opcionais.

| Ferramenta | Para quê |
| --- | --- |
| Elixir 1.19 / OTP 27 | o app |
| Docker | PostgreSQL de dev e teste (porta 5434) |
| ffmpeg | leitura de metadados, tags, ganho |
| mp3gain *(opcional)* | ganho sem perda em MP3 |
| yt-dlp *(opcional)* | importação do YouTube |
| Python 3.11+ e librosa *(opcional)* | BPM/tom/marcadores offline |
| claude CLI *(opcional)* | classificação de gênero e sugestões por IA |
| Chave do Soundcharts *(opcional)* | enriquecimento de metadados (`.env`) |

No macOS, o Beatgrid dá preferência ao yt-dlp instalado em
`~/Library/Application Support/beatgrid/yt-dlp/bin/yt-dlp`. Também aceita o executável do sistema.

### macOS

```sh
brew install elixir ffmpeg           # + opcionais: mp3gain yt-dlp
```

Para instalar as dependências opcionais de áudio em um ambiente isolado:

```sh
python3 -m venv "$HOME/.local/share/beatgrid/audio-venv"
source "$HOME/.local/share/beatgrid/audio-venv/bin/activate"
python3 -m pip install -r priv/scripts/requirements-audio-gpu.txt
```

O arquivo GPU instala WebGPU (`wgpu`) para acelerar o mesmo redutor vocal em
Metal (Apple), Vulkan (AMD/NVIDIA no Linux e Windows) ou Direct3D 12 (Windows). Não baixa
modelos de IA. A GPU física é opcional; adaptadores de software, operações acima
dos limites verificados e falhas de dispositivo usam o mesmo grafo na CPU. Os
resultados foram validados em hardware Apple M4 Max (Metal), Steam Deck AMD
(RADV/Vulkan) e NVIDIA RTX 5070 (Windows, Direct3D 12 e Vulkan). O CI também
testa o shader via Vulkan de software, sem alegar desempenho em GPU.
Inicie o Beatgrid com o ambiente Python escolhido no PATH.
Para validar uma GPU física, execute `BEATGRID_TEST_GPU=1 python3 -m unittest discover -s priv/scripts -p '*_test.py'`.
No Linux, instale `requirements-audio-gpu.txt` em vez do arquivo CPU se houver
uma GPU com driver Vulkan compatível.

Para validar apenas a análise Python em um Windows com Python 3.11+ e driver
compatível (PowerShell, sem instalar o servidor Phoenix):

```powershell
python -m venv .venv
.\.venv\Scripts\python.exe -m pip install -r priv/scripts/requirements-audio-gpu.txt
$env:BEATGRID_TEST_GPU = "1"
.\.venv\Scripts\python.exe -m unittest discover -s priv/scripts -p "*_test.py"
```

### Linux (Debian/Ubuntu)

```sh
# Elixir/OTP: recomendado via asdf (https://asdf-vm.com) ou pacotes da distro
sudo apt install ffmpeg              # + opcionais: mp3gain yt-dlp
python3 -m venv "$HOME/.local/share/beatgrid/audio-venv"  # opcional
source "$HOME/.local/share/beatgrid/audio-venv/bin/activate"
python3 -m pip install -r priv/scripts/requirements-audio.txt
```

### Subir o app

Se usa asdf, rode `asdf install` na raiz do projeto com os plugins de Erlang e Elixir instalados. Confira as versões de `elixir --version` com `.tool-versions`. Se o terminal escolher o Homebrew primeiro, rode `export PATH="${ASDF_DATA_DIR:-$HOME/.asdf}/shims:$PATH"`.

```sh
cp -n .env.example .env              # mantém a configuração local existente
```

Antes de iniciar o banco, confira a porta. Se a 5434 estiver ocupada, escolha uma porta livre e coloque, por exemplo, `BEATGRID_DB_PORT=55434` no arquivo `.env`. Para os testes, use o mesmo valor em `.env.test`. A biblioteca de desenvolvimento fica em `~/Music/DJ`. Se já usa essa pasta, confira o conteúdo antes de importar ou organizar faixas.

```sh
docker compose up -d --wait db       # aguarda o PostgreSQL responder
mix setup                            # dependências, banco, gêneros e recursos da interface
mix beatgrid.init_library            # cria as pastas de gêneros, entrada e quarentena
mix phx.server                       # http://localhost:4003
```

O Mix separa a compilação por versão do Elixir, versão principal do OTP e ambiente. Você também pode iniciar com `iex -S mix phx.server`. Prefira o caminho padrão nos scripts para manter esse isolamento.

**Para atualizar uma instalação existente**, encerre o servidor anterior no IEx com `System.stop()`. Com o PostgreSQL ligado, rode:

```sh
git pull --ff-only && bin/dev
```

O comando usa as versões do asdf quando disponível, busca as dependências do `mix.lock`, aplica migrações pendentes e abre o Phoenix com IEx na porta `4003`. Para escolher outra porta livre, use `PORT=4002 bin/dev`. Se o Hex avisar que sua sessão pessoal expirou, renove-a com `mix hex.user auth`. Os pacotes Hex do Beatgrid são públicos.

Para integrações opcionais, copie os valores para os campos correspondentes do `.env` do projeto e reinicie o servidor.

### Testes e qualidade

```sh
mix test     # testes Elixir com banco separado e serviços externos simulados
mix lint     # format + credo --strict + sobelow + dialyzer
```

Para conferir a análise sem abrir o app, use o Python com as dependências de [áudio](priv/scripts/requirements-audio.txt) e rode `python3 priv/scripts/analysis_accuracy_test.py -v`. O teste cria sinais sintéticos em memória e em uma pasta temporária. Não lê a biblioteca nem usa o banco. Com `ffmpeg` e `ffprobe` no PATH, também compara o BPM do mesmo WAV na faixa, no trecho do set e nos marcadores.

A grade conta um acerto até 35 ms da batida esperada. A precisão mostra quantas das batidas detectadas estavam certas. A cobertura mostra quantas das esperadas foram encontradas. Cada trecho precisa de pelo menos 95% nas duas medidas. O teste também verifica o tom, as pausas e o erro do ponto de entrada. A decisão de usar uma entrada em gravações reais ainda depende de escuta.

#### Comparar com uma gravação de ouvido

1. Abra [tools/escuta.html](tools/escuta.html) no navegador, a partir do projeto baixado. Escolha uma faixa local. A página funciona sem servidor e começa pausada.
2. Ouça primeiro. Ajuste a posição com a onda e as setas de 10 ms. Use `E` para o primeiro som sustentado e `B` para cada batida que reconhecer. Para medir a grade, pause e confira as marcas de perto. Marcar enquanto toca inclui o atraso da sua mão. Se souber o BPM ou o tom, preencha os campos.
3. Clique em **Salvar marcações**. O arquivo `marcacoes.json` identifica a gravação pelos bytes. Guarde-o em privado junto à versão original da faixa.
4. Com as dependências de análise acima, rode o comando na pasta do projeto. Substitua os dois nomes pelos caminhos dos seus arquivos.

```sh
python3 priv/scripts/compare_marks.py "faixa.wav" "marcacoes.json"
```

As duas grades mostram quantas marcas ficaram a até 35 ms de uma batida e o erro de cada marca, em ordem. Um valor positivo indica que a detecção veio depois. A amostra só mede os pontos que você marcou. O comando aceita `--json` e recusa outra versão do áudio, mesmo se ela tiver o mesmo nome.

O CI executa `mix hex.audit` separadamente. Se houver avisos sobre dependências ou a auditoria falhar, o GitHub exibe um alerta e segue com o lint e os testes. O comando local mantém o código de saída original.

### GitHub Releases

Para publicar uma versão do app, um mantenedor executa **Actions → macOS → Run workflow** na branch `main`. O menu acompanha essas versões publicadas. Um merge por si só não dispara instalação. Se houver uma nova versão do próprio menu, substitua o app em Aplicativos pelo ZIP atualizado após encerrá-lo.

### Elixir Agent Kit

O [Elixir Agent Kit](https://hexdocs.pm/elixir_agent_kit/instalacao.html) é uma dependência Hex de desenvolvimento e testes. Após `mix deps.get`, rode `mix agent_kit.check` para conferir as referências locais. Para atualizar dentro da faixa `~> 1.2`, rode `mix deps.update elixir_agent_kit`, revise `mix agent_kit.sync --dry-run`, aplique com `mix agent_kit.sync` e repita o check.

## Arquitetura em uma nota

Contextos por domínio com módulos de query dedicados; toda integração externa
é um behaviour com adapter real + mock (Mox); jobs pesados rodam em background
(Oban) com progresso ao vivo via PubSub; erros são dados (`{:ok, _}` /
`{:error, _}`); TDD com gate estrito. Detalhes em `docs/playbook/` e
`AGENTS.md`.

## Licença

[MIT](LICENSE) — software livre: use, estude, modifique e distribua à vontade.

---

Um projeto pessoal, feito para a mala de um DJ de forró.
