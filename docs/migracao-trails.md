# Migração do backend para Trails

Plano de migração do `backend/` (Tcl 8.6, servidor HTTP próprio) para
[Trails](https://github.com/mobilemindtech/trails) (Tcl 9), incorporando a API
`codebuild-app` (Node/Express), que será desligada.

## 1. Objetivos

1. Trocar a infraestrutura caseira (HTTP, router, websocket, JSON, templates,
   pool MySQL, JWT) pelo Trails/tfast/tcldb/sjson.
2. Falar com o Docker pela **Engine API** (HTTP no socket Unix, via FFI do tjit)
   em vez de executar o CLI e interpretar a saída.
3. Falar com a AWS pelas **APIs HTTP** (SigV4) em vez do `aws` CLI.
4. Absorver o `codebuild-app`: mesmos campos e **mesmos endpoints**, para o
   cliente CLI (versão, build) e os buildspecs (`/env`) continuarem
   funcionando sem mudança.
5. Manter o contrato atual com o frontend Scala.js (`{data, error, message}`,
   chaves camelCase, paths `/api/...`), salvo ajustes pequenos combinados.

## 2. Estrutura alvo

```
app.tcl
app/conf/application.yaml
app/bootstrap.tcl                 seed do admin, checagens de ambiente
app/migrations/                   001_initial.sql (db.sql atual) + novas
app/domain/                       Stack, App, AppBuild, Stat (+ stats_*), User
app/services/                     StackService, AppService, AppBuildService, StatService
app/lib/docker/                   DockerClient (Engine API via FFI)
app/lib/aws/                      SigV4, credenciais, CodeBuild, Logs, ECR, S3
app/handlers/                     compat codebuild-app (/env, /api/app/*), SPA
app/controllers/                  API do SPA (/api/...), LogsController (ws)
app/jobs/                         UpdateBuildingApps (every 10)
app/assets/                       saída do Scala.js (main.js, css)
app/views/index.html              shell do SPA
tests/
```

A ordem de carga do Trails é domain → services → … → handlers → controllers;
`app/lib` entra como subpasta de services (ou é carregado no `boot`).

## 3. Docker: Engine API via FFI (tjit)

### Transporte

O `dockerd` serve HTTP/1.1 em `/var/run/docker.sock`. O Tcl não abre socket
Unix; o tjit tem FFI (`tjit::ffi::lib/func/struct`) e `tjit::net::fd`.

- `socket(AF_UNIX, SOCK_STREAM)` + `connect` com `struct sockaddr_un`
  (libc via `tjit::ffi`).
- Transformar o fd num **canal Tcl** (para usar `puts/gets/chan event` no
  event loop do worker). Duas opções, a validar num spike:
  1. `Tcl_MakeFileChannel(fd, TCL_READABLE|TCL_WRITABLE)` +
     `Tcl_RegisterChannel` da libtcl9.0 pelo FFI;
  2. `dup2(unix_fd, fd_de_um_canal_existente)` (ex.: lado de `chan pipe`,
     cujo fd vem de `tjit::net::fd`), e o canal passa a ler/escrever o socket.
- Por cima, um cliente HTTP/1.1 mínimo: request, status, headers,
  `Content-Length` e `Transfer-Encoding: chunked`, `Connection: close`
  (uma conexão por chamada; simples e suficiente).
- Versão da API fixada (`/v1.47/...`, ou a negociada via `GET /version`).

**Spike (fase 1): validado** em `spikes/docker_unix.tcl`. `socket`/`connect`
da libc pelo FFI; o fd vira canal com `Tcl_MakeFileChannel` +
`Tcl_RegisterChannel` (o ponteiro do interp vem de `::jtmir::interp`), sem
`dup2`. Testado: `/version`, `/services`, `/tasks`, 404 estruturado e
`/services/{id}/logs?follow=1` (chunked + frames multiplexados) com
`chan event`, inclusive dentro de threads (como os workers do tfast).
~14 ms por chamada; a primeira (~400 ms) carrega o FFI.

### Mapeamento

| Hoje (CLI) | Engine API |
|---|---|
| `service ls` | `GET /services` (+ `GET /tasks` para réplicas reais) |
| `service ps ID` | `GET /tasks?filters={"service":["ID"]}` |
| `node ls` / `node ps` | `GET /nodes`, `GET /tasks?filters={"node":["ID"]}` |
| `service rm` | `DELETE /services/{id}` |
| `service update --force` | `GET /services/{id}` → `TaskTemplate.ForceUpdate+1` → `POST /services/{id}/update?version=N` |
| `service logs -f --tail N` | `GET /services/{id}/logs?follow=1&stdout=1&stderr=1&timestamps=1&tail=N` (stream multiplexado: header de 8 bytes por frame) |
| `stack rm S` | serviços, redes, secrets e configs com label `com.docker.stack.namespace=S` → `DELETE` |
| `stack deploy` | **continua CLI** (`docker stack deploy --with-registry-auth -c -`): é lógica do cliente |
| `docker login` ECR | **continua CLI**, mas com a senha vinda da API do ECR (`--password-stdin`), sem `aws` CLI |

Respostas para o frontend mantêm os campos atuais (`id`, `name`, `image`,
`replicas`, `ports`…), montados a partir do JSON (acaba o `split ,` que quebra
com múltiplas portas). Dá para expor também o erro da task (`Status.Err`).

## 4. AWS: APIs HTTP com SigV4

O `aws` CLI já devolve JSON, então o ganho de confiabilidade é menor que no
Docker; os ganhos são: sem processo Python por chamada (~0,5–1 s cada), sem
`aws logs tail --follow` preso num pipe, erros estruturados, sem depender do
CLI instalado/configurado no servidor.

- **Assinatura SigV4**: HMAC-SHA256 já existe em `::trails::auth::crypto::hmac`
  (libcrypto via tjit); SHA-256 do payload pelo mesmo caminho.
- **HTTPS**: `http` + `tls` (já é requisito do Trails) ou o pacote `request`.
- **Credenciais** (cadeia): variáveis `AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY`/
  `AWS_SESSION_TOKEN` → arquivo de credenciais (perfil) → role da instância
  EC2 (IMDSv2, com renovação antes de expirar).

| Hoje (CLI) | API |
|---|---|
| `codebuild start-build` | `CodeBuild_20161006.StartBuild` (pode enviar `environmentVariablesOverride` com IMAGE_TAG etc.) |
| `codebuild stop-build` | `StopBuild` |
| `codebuild batch-get-builds` | `BatchGetBuilds` |
| `codebuild list-builds-for-project` | `ListBuildsForProject` |
| `codebuild delete-build-batch` (comando errado hoje) | `BatchDeleteBuilds` |
| `logs get-log-events` | `Logs_20140328.GetLogEvents` |
| `logs tail --follow` | `GetLogEvents` com `nextForwardToken`, polling a cada ~2 s (`after` no worker) → websocket |
| `ecr get-login-password` | `AmazonEC2ContainerRegistry_V20150921.GetAuthorizationToken` |
| `s3 ls` / `s3 cp` (stats) | `ListObjectsV2` / `GetObject` (REST, XML) |

**Spike (fase 1)** em `spikes/aws_sigv4.tcl`: assinador confere com os
vetores da suíte oficial de SigV4 (get-vanilla, post-vanilla, query order);
HTTPS + protocolo JSON 1.1 chegam à CodeBuild (credencial falsa →
`UnrecognizedClientException`). Falta a chamada real com credencial válida.
Usar `-keepalive` no `http` para não pagar o handshake TLS a cada chamada.

Credenciais e política IAM: ver [aws-iam.md](aws-iam.md).

Prioridade: CodeBuild + Logs + ECR primeiro (fluxo de build/deploy); S3 dos
stats depois.

## 5. Unificação com o codebuild-app

### Campos (`apps` do codebuild-app ↔ `aws_codebuild_apps` daqui)

| codebuild-app (`apps`) | swarm-adm | Destino |
|---|---|---|
| `id` | `id` | `id` |
| `alias` | — | **novo**, `unique not null` (chave usada pelo CLI) |
| `variable_name` (`"none"` = sem variável) | `stack_var_name` | `stack_var_name` (mantém `none`; `/env` o ignora) |
| `version_tag` | `version_tag` | `version_tag` |
| `aws_ecr_repository_name` | idem | idem |
| `aws_code_build_project_name` | `aws_project_name` | `aws_project_name` |
| `aws_account_id`, `aws_region` | idem | idem |
| `code_base` | idem | idem |
| — | `aws_url`, `build_vars`, `building`, `last_build_at` | mantidos |
| — | `stack_id not null` | `stack_id not null`: **todo app tem stack** |
| `created_at`, `updated_at` | idem | idem |

Migration `00N_app_alias.sql` (coluna `alias`, unique) e um comando de
importação única dos registros do banco `codebuild`
(`./app.tcl import-codebuild`):

- casa por `aws_ecr_repository_name` com o app que já existe aqui (completa
  `alias` e os campos que faltam; `version_tag` do codebuild-app prevalece,
  por ser a fonte usada hoje pelos builds);
- app sem correspondência precisa de stack: o comando recebe um mapa
  `alias → stack` (arquivo) e **recusa** importar quem não tiver stack,
  listando os pendentes, em vez de criar app órfão;
- roda em modo `-dry-run` primeiro, mostrando o que será criado/alterado.

### Regra de versão (uma só)

Hoje há duas: o codebuild-app incrementa/decrementa a última casa decimal
mantendo a precisão (`1.09`→`1.10`, `1.9`→`2.0`, `1.009`→`1.010`, com float +
`toFixed`); o swarm-adm arredonda para 2 casas e soma 0,01. Unificar numa proc
com aritmética inteira sobre a string (mesmo resultado do codebuild-app, sem
erro de float), usada pelos endpoints de versão e pelo start de build.

### Endpoints de compatibilidade (mesmo path, mesmo formato)

Respostas **sem** o envelope `{data…}`: exatamente como o Node responde hoje.

| Endpoint | Auth hoje | Resposta |
|---|---|---|
| `GET /healthcheck` | pública | `ok` |
| `GET /env` | pública | texto: `export VAR=versao` por app (pula `none`) |
| `GET /env/:app_name` (ECR repo) | pública | texto: `IMAGE_TAG`, `IMAGE_REPO_NAME`, `AWS_DEFAULT_REGION`, `AWS_ACCOUNT_ID`, `CODE_BASE` |
| `GET /env/:app_name/:field` | pública | texto: o valor, ou `not_found` |
| `GET /api/app/list` | Basic | `[{id, alias, version_tag, last_update, aws_ecr_repository_name, aws_code_build_project_name}]` (404 se vazio) |
| `GET /api/app/info/:alias` | Basic | o objeto acima |
| `GET /api/app/version/current/:alias` | Basic | `{curr_version, last_version, last_update}` |
| `GET /api/app/version/increment/:alias` | Basic | idem (`?redirect=` faz 302) |
| `GET /api/app/version/decrement/:alias` | Basic | idem |
| `POST /api/app/update/alias` | Basic | `{status, rows_affected}` |
| `POST /api/app/update/codebuild-project-name` | Basic | `{status, rows_affected}` |

`last_update` no formato `DD/MM/YYYY HH:mm`. Erro de alias inexistente:
`{error: true, message: "alias X not found"}` com status 200 (como hoje).

Auth: as rotas `/api/app/*` aceitam **Basic** (validado contra os usuários do
Trails com `login_user`, em vez da senha fixa no código) e também `Bearer`.
`/healthcheck` continua pública. `/env*` pede o `ENV_TOKEN` (ou as
credenciais de `/api/app/*`).

### O que o cliente CLI (cloud4s) usa

`core/src/main/scala/io/cloud4s/cli/Cli.scala`, objeto `api`; configuração em
`~/.cloud4s` (`codebuild.url`, `codebuild.username`, `codebuild.password`):

- `GET /api/app/version/{increment,decrement,current}/:alias` → lê
  `{last_version, curr_version, last_update}`;
- `GET /api/app/info/:alias` e `GET /api/app/list` → lê `id`, `alias`,
  `version_tag`, `aws_ecr_repository_name`, `aws_code_build_project_name`,
  `last_update` (a lista fica em cache local);
- `POST /api/app/update/alias` com `{from_alias, to_alias}` e
  `POST /api/app/update/codebuild-project-name` com `{alias, project_name}`;
- sempre `Authorization: Basic`, `Content-Type`/`Accept: application/json`;
  qualquer status diferente de 200 é erro.

Para migrar o CLI basta trocar `codebuild.url` (e o usuário/senha, que passam
a ser um usuário do Trails). `/env*` não é usado pelo CLI (só buildspecs).

**Bug a corrigir:** o CLI manda `from_alias` = alias atual e `to_alias` = novo,
mas o Node faz `set alias = from where alias = to`: hoje o comando de renomear
não altera nada. A nova API faz `set alias = to_alias where alias = from_alias`.

### Endpoints novos para o CLI (build)

Hoje o CLI faz build, status, stop e logs **localmente com o `aws` CLI**
(`CodeBuildStart`, `CodeBuildStatus`… em `CliArgs.scala`), usando o nome do
projeto do cache da lista. O swarm-adm também inicia builds, mas por id e sem
auth (`GET /api/aws/build/start/:id`, `auth: false`). Proposta: endpoints por
alias, e o CLI passa a chamá-los (os builds ficam registrados aqui, com
versão e logs, e a máquina do dev não precisa de credenciais AWS):

| Endpoint | |
|---|---|
| `POST /api/app/build/start/:alias` | incrementa a versão (opcional `?increment=0`), `StartBuild`, registra o build |
| `GET /api/app/build/status/:alias` | último build: fase, status, versão |
| `POST /api/app/build/stop/:alias` | `StopBuild` do build em andamento |
| `GET /api/app/build/logs/:alias` | logs do último build (texto) |

A tela antiga do codebuild-app (`/`, `/app`, pug) é substituída pelo SPA.

## 6. API do SPA (mantida)

Paths atuais em `/api/...` (stack, stats, aws/codebuild/app, aws/build,
docker/service, docker/stack, servers) atrás de `roles: [admin, api]` (sessão ou
Bearer). Controllers com `route-prefix /api`, `csrf false`, respostas com o
helper `{data, error, message}` e chaves camelCase (parte `json` dos campos do
ActiveRecord). Os CRUDs mantêm o formato atual (`PUT`/`DELETE` com id no body).

`GET /api/aws/build/*` hoje é `auth: false`: passa a exigir auth.

## 7. Autenticação

- Usuários na tabela `app_user` (`./app.tcl generate auth`), admin criado no
  `on start` a partir de `ADMIN_EMAIL`/`ADMIN_PASSWORD`.
- `POST /login` em JSON devolve `{token, user, roles}` e grava o cookie
  `trails_session`. Frontend: mandar `otp` em vez de `code`.
- 2FA pelo TOTP nativo do Trails; sai o authenticatorapi.com e
  `/api/authenticator/*` (a tela de pair do front muda ou sai).
- Token fixo de API (`tokens.api` atual): filtro `enter` no grupo `/api`.
- Sai o JWT caseiro (`security/jwt.tcl`).

## 8. WebSocket

`LogsController` com `websocket true` e `roles {websocket admin}` (autentica pelo
cookie da sessão; `origin_check` ligado). Mensagens atuais mantidas
(`{msgType, msg}`: `logStart`, `logStop`, `awsLogsStreamStart`,
`awsLogsStreamStop`). Docker: conexão de logs da Engine API com `chan event`
no worker, frames decodificados → `my send`. AWS: polling do `GetLogEvents`.
Encerrar o stream no `on_close`.

## 9. Jobs

`UpdateBuildingApps` (`every 10`): atualiza builds em andamento via
`BatchGetBuilds` e libera `building` ao terminar. Os jobs de stats
(`job_server_stats`, `job_docker_stats`) estão desligados hoje: decidir se
voltam.

## 10. Fases

1. **Spikes**: socket Unix via FFI + cliente HTTP mínimo (`GET /services`);
   SigV4 com uma chamada `BatchGetBuilds`. Define se seguimos com FFI/HTTP.
2. **Esqueleto Trails**: `tclp.yaml`, `application.yaml` (MySQL por
   `DB_*`), migration 001 a partir de `resources/db.sql`, auth, SPA servido.
3. **Domínio e CRUDs**: Stack, App (campos unificados), AppBuild, Stats.
4. **Compat codebuild-app**: `/env*`, `/api/app/*`, regra de versão,
   importação dos dados; testes comparando com as respostas do Node.
5. **Docker**: `DockerClient` e endpoints `/api/docker/*`.
6. **AWS**: CodeBuild/Logs/ECR, build por alias, job de builds.
7. **WebSocket** de logs.
8. **Frontend**: login com `otp`, campos novos do app (alias), tela de pair.
   **CLI (cloud4s)**: nova `codebuild.url`; depois, build/status/stop/logs
   pelos endpoints novos em vez do `aws` CLI local.
9. **Virada**: systemd com `./app.tcl prod`, DNS/porta do codebuild-app
   apontando para cá, desligar o Node, remover o legado.

## 11. Riscos e pontos em aberto

- **Tcl 9 + tjit + libcrypto + tdbc::mysql** no servidor de produção.
- **Encoding** no Tcl 9: canais são `-profile strict` por padrão; logs com
  bytes inválidos exigem `-profile replace`.
- **Workers bloqueados**: chamadas síncronas (HTTP AWS, `stack deploy`)
  prendem o worker; usar `workers >= 2` e chamadas assíncronas no streaming.
- **Bugs atuais que somem**: `stack_service::exists` chama `delete`;
  `aws::delete_build` usa comando inexistente; no codebuild-app,
  `/api/app/update/alias` troca `from`/`to` (o rename do CLI não funciona).
- **Importação**: apps do codebuild-app sem stack correspondente bloqueiam a
  importação até receberem uma stack.
- **Segredo versionado**: o `server.js` do codebuild-app tem usuário e senha
  do Basic auth no código (está no histórico do git): trocar essa senha na
  virada.

## 12. Andamento

### Fase 1 (spikes): concluída

- `spikes/docker_unix.tcl`: Engine API via FFI, inclusive em threads.
- `spikes/aws_sigv4.tcl`: vetores da suíte SigV4 e chamadas reais à
  CodeBuild (ListProjects, ListBuildsForProject, BatchGetBuilds).

### Fase 2 (esqueleto): concluída, em `backend/`

O backend antigo foi removido da árvore (fica no histórico do git). Os
arquivos dele que nunca estiveram no git (`configs/configs.json` com os
segredos, `app.log`, `.idea/`) estão em `.legacy-backend-local/` (ignorada).

- `trails create` + `tclp.yaml` (dependências em `.tcl/`, fora do git).
- `application.yaml`: porta 5151, MySQL em dev (`swarm_adm_dev`), teste
  (`swarm_adm_test`) e prod (`DB_*`), auth ligada, seção `swarm`
  (token fixo, socket do Docker, região AWS), CSP com as CDNs do SPA,
  CSRF isento em `/login` e `/api/*` (JSON + `origin_check`).
- Migrations: `001_initial` (o `db.sql`, idempotente), `002_create_app_user`,
  `003_app_alias` (alias único, preenchido a partir do repositório ECR).
- `User` + seed do admin por `ADMIN_EMAIL`/`ADMIN_PASSWORD`.
- SPA: `public/assets` (cópia de `backend/public/assets`), `index.html` em
  `app/views/index`, deep links `/app/*`, `/docker/*`, `/adm/*`, `/stats/*`.
- Testes (`./app.tcl test`, precisa de `DB_PASSWORD`): SPA, deep links,
  assets, 404, login JSON (token + cookie) e login inválido.
- Verificado com o servidor real: login JSON e SPA no Chromium sem
  violações de CSP.

O build do frontend (`frontend/build.sbt`) continua escrevendo em
`backend/public/assets/js`, que é o mesmo caminho na estrutura nova.

### Problemas encontrados no Trails (corrigidos em `trails-app/.tcl/trails`, sem commit)

1. **`./app.tcl generate auth` quebra**: `gen_auth` chama
   `template user.tcl $m` sem a chave `fields` (`key "fields" not known in
   dictionary`). Contornado escrevendo `User` e a migration à mão.
2. **Filtro `asset` e `Leave` de `trails::assets`**: `Digest` usa
   `sha2::sha256 -filename` do tcllib, que (a) leva ~15 s para 3 MB no Tcl 9
   (Tcl puro, sem acelerador) e (b) lê o arquivo com `fileevent` + `vwait`.
   O `vwait` roda o event loop no meio da requisição: outra requisição entra
   no mesmo worker e corrompe o estado global do SimpleTemplater
   (`can't unset "object"`) e do tfast (`key "target" not known`); as
   primeiras requisições fecham sem resposta. Correção sugerida: hash com a
   libcrypto via tjit (`EVP_Digest`, como `trails::auth::crypto`), lendo o
   arquivo de forma síncrona. Contornado no app: o SPA usa `?t=<mtime>` em
   vez de `|asset` (e não `?v=`, que dispara o `Leave`).

Correções (suíte do Trails: 181/181):

- `template_generator.tcl`: `fields` opcional em `template` (o
  `generate auth` volta a funcionar); teste `generate_auth`.
- `auth/crypto.tcl`: `sha256` e `sha256_file` (EVP_DigestInit/Update/Final
  em blocos de 1 MB, leitura bloqueante); `assets/assets.tcl`: `Digest` usa
  `sha256_file` (sem libcrypto: sha2 do tcllib sobre o conteúdo lido de uma
  vez, nunca `-filename`). Testes: vetores conhecidos, arquivo de vários
  blocos e `asset_no_event_loop` (falha com o código antigo).

Depois de publicar o Trails (`tclp install` no backend): voltar o SPA para
`{{"assets/js/main.js"|asset}}` (cache `immutable`) e tirar o `?t=`.

### Fase 3 (domínio e CRUDs do SPA): concluída

- `app/domain/models.tcl`: `Stack` (`stacks`), `App` (`aws_codebuild_apps`,
  `alias` único, `stack_id` obrigatório), `AppBuild`
  (`aws_codebuild_app_builds`) e `Stat` (`stats`). Os nomes JSON são os do
  `models.scala` (camelCase; `updated_at` do Stack e `aws_s3_uri`/`type` do
  Stats em snake case, como o SPA lê).
- Services: `StackService` (não remove stack com apps), `AppService`
  (`building` e `last_build_at` só pelos builds; stack precisa existir;
  versão validada; `clone` gera `alias-copy`, `alias-copy-2`...;
  `step_version` para o `/api/app/version/*` da fase 4), `AppBuildService`,
  `StatService` (`feed` só aceita tabelas `stats_*` e colunas reais delas,
  com valores ligados: o backend antigo montava o SQL com strings).
- `app/handlers/api.tcl` + `api_crud.tcl` e o grupo `/api` em `web.routes`:
  envelope `{error, messages, data}`, erros `{error, message, errors}`
  (422 de validação, 400 de JSON inválido, 404, 401 em JSON com
  `WWW-Authenticate: Bearer`), id no corpo em PUT/DELETE, token fixo
  `swarm.api_token`, `/api/authenticator/enabled`.
- `004_build_columns`: `build_id` até 255 (o id do CodeBuild é
  `<projeto>:<uuid>`, mais de 50), logs e `start_time` anuláveis (só existem
  segundos depois do `StartBuild`).
- `::swarm::version_step`: a regra do codebuild-app em inteiros
  (`1.09`→`1.10`, `2`→`2.1`; 1 a 3 casas; nunca negativa).
- Respondem 501 até a fase 5 (precisam da AWS): `/api/aws/build/start|stop`,
  `PUT /api/aws/build` (refresh) e `/api/stats/report|line-chart|pie-chart`.
- Testes: `tests/api.test` (17) + `tests/index.test` (8), 25/25. Verificado
  com `serve dev` (login, listas, 404 em JSON).

### Fase 4 (compatibilidade com o codebuild-app): concluída

- `app/handlers/compat.tcl`, com os paths e o JSON do codebuild-app, sem
  envelope: `/healthcheck`, `/env`, `/env/:app_name`,
  `/env/:app_name/:field` (públicos, em texto, como antes) e `/api/app/list`,
  `info`, `version/current|increment|decrement` e `update/alias|codebuild-project-name`.
- `/api/app/*` aceita Basic com um usuário do app (roles `admin` ou `cli`,
  sem TOTP), Bearer ou o token fixo. O cookie do SPA não vale, porque os GETs de
  versão alteram dados (um `<img>` de outro site mandaria o cookie). Os logins
  Basic aprovados ficam 5 min em cache por worker (o PBKDF2 custa ~0,3 s),
  com chave HMAC; erros de senha contam no lockout do Trails.
- Diferenças em relação ao codebuild-app, todas a favor do cliente:
  - o update de alias faz `set alias = to where alias = from` (lá estava
    invertido) e valida o alias novo (422 se já existe);
  - alias inexistente: 404 com `{error, message}` (lá: 200 com erro em
    `version/*`, ou requisição pendurada em `info`/`list`/`/env/:app`);
  - lista vazia: `[]`;
  - `?redirect` só aceita path deste site (lá: qualquer URL);
  - `/env/:app_name` procura pelo repositório ECR (o mais antigo, se houver
    dois) e, se não achar, pelo alias.
- `bin/import-codebuild-app.tcl` + `ImportService`: lê a tabela `apps` (MySQL,
  senha em `CODEBUILD_DB_PASSWORD`) ou um JSON, casa por repositório ECR (com
  dois apps do repositório, pelo alias) e atualiza alias, versão, variável e
  projeto. Um app novo precisa de `-stack ALIAS=STACK` ou de `-default-stack`;
  sem stack, nada é importado. Tem `-dry-run`, é tudo ou nada e pode ser
  repetido (na segunda passada, tudo é update).
- Testes: `tests/compat.test` (18; total 43/43). Smoke com `serve dev`:
  Basic, cache, 401 e 404.

#### Virada do codebuild-app

1. `./app.tcl user prod add cloud4s -roles cli` (pede a senha no terminal;
   usuário próprio do CLI, sem TOTP; senha nova, não a do `server.js`).
2. `bin/import-codebuild-app.tcl -env prod -host ... -db ... -user ...
   -dry-run` e, sem problemas, a mesma linha sem `-dry-run`.
3. No cloud4s: `codebuildUrl` apontando para o swarm-adm e o usuário e a
   senha do passo 1.
4. Nos buildspecs do CodeBuild que fazem `curl .../env/...`: trocar o host e mandar
   `Authorization: Bearer $ENV_TOKEN`.
5. Desligar o codebuild-app.

### Fase 5 (Docker via FFI e AWS via HTTP): concluída

- `app/services/docker.tcl` (`::docker`): o spike promovido a cliente.
  Chamadas JSON, erros `DOCKER <status>` com a mensagem do dockerd, filtros,
  logs sem follow (frames) e com follow (`chan event`, para o websocket da
  fase 6), e `json_member`, que devolve o `Spec` como texto para o
  `service update --force` sem perder os tipos.
- `DockerService`: `services` e `tasks` (no formato do `docker service ls/ps`),
  `service_rm`, `service_update` (ForceUpdate + 1), `service_logs_file`
  (tasks em execução para `swarm.docker.logs_dir`, link
  `link:local:/download/logs/...`), `stack_deploy` (CLI, com o compose
  montado a partir das versões dos apps; antes do deploy, `docker login` no
  ECR com o token de `GetAuthorizationToken`, sem o aws CLI) e `stack_rm`
  (pela API: services, secrets, configs e networks com o label
  `com.docker.stack.namespace`).
- `app/services/aws.tcl` (`::aws`): SigV4, JSON 1.1 e S3 (GET e ListObjectsV2
  com paginação; segue o `x-amz-bucket-region`; path-style para bucket com
  ponto). Credenciais vêm do env, do arquivo ou da role da instância
  (IMDSv2, renovada 5 min antes de expirar).
  - **Sem event loop**: o `http::geturl` faz `vwait`, o que é proibido num
    handler do tfast (o mesmo problema do `sha2 -filename`). O cliente usa
    `tls::socket` bloqueante.
  - **Hostname verificado à mão**: o tls 1.7 só verifica a cadeia (um
    `-servername` errado passava). O cliente lê os `dNSName` do
    subjectAltName do certificado e aplica a regra de wildcard da RFC 6125.
    Testado contra codebuild, logs, ecr e s3 (virtual host).
- `AppBuildService`: `start` (versão nova = `version_step +1`;
  `environmentVariablesOverride` com `IMAGE_TAG` e as demais variáveis do
  `/env/:app` mais as `build_vars` do app no formato `NOME=valor`), `refresh`,
  `stop`, `refresh_running`. Job `UpdateBuildingApps` a cada 30 s.
  - Mudanças de comportamento: o app só recebe a versão do build quando o
    status é `SUCCEEDED` (o antigo copiava em qualquer `COMPLETED`). "Em
    build" significa um build não terminado no CodeBuild, não o flag
    `building`, que podia ficar preso. A versão nova segue a regra do cloud4s
    (`1.9`→`2.0`; o antigo fazia `+0.01` em float).
  - Buildspecs que fazem `curl /env/:app` (resolvido no servidor, sem mexer
    neles): enquanto um build iniciado pelo swarm-adm está em andamento,
    `/env/:app_name` e `/env/:app_name/IMAGE_TAG` devolvem a versão do build.
    O `/env` geral, usado no deploy, continua com a versão do app.
- `StatService`: `content` (S3, com `*` concatenando os objetos que começam
  com o prefixo, como antes), `line_chart` e `pie_chart`.
- `/api` exige o header `Authorization` (o cookie sozinho não vale), porque
  os GETs de rm, deploy, start e clone alteram o swarm. `/download/logs/:file`
  (só leitura) aceita o cookie, pois o SPA abre o link numa aba nova.
- Bugs encontrados pelos testes e corrigidos: o `string match
  {[A-Za-z0-9._~-]}` deixava passar `{`, `]` e `}` sem codificar (o `~-]` vira
  intervalo), tanto no encode dos filtros do Docker quanto no `uri_encode` do
  SigV4.
- Testes: `tests/swarm.test` (22: vetores SigV4, hostname, frames, chunked,
  Spec, encode, CodeBuild e S3 com stubs, dockerd local em leitura). Total
  65/65. Smoke com `serve dev`: ls, ps e rm inexistente pelos workers.

### Fase 6 (websocket de logs e ajustes no SPA): concluída

- `LogsController` em `/ws`, com o protocolo do backend antigo
  (`{msgType, msg}`): `logStart`/`logStop` (docker service logs -f pela API)
  e `awsLogsStreamStart`/`Stop` (CloudWatch `GetLogEvents` a cada 2 s,
  seguindo `nextForwardToken`, até o build terminar e não haver evento
  novo). Um stream por conexão; um cliente que fecha encerra o stream.
- Segurança: o upgrade exige sessão (o cookie `trails_session`, que o
  navegador manda) e o `origin_check` recusa outros sites. Verificado no
  servidor real: 401 sem sessão, 403 com `Origin` de outro site, fluxo
  completo com os logs do serviço local. O backend antigo não autenticava o
  websocket. (O cliente `websocket` do tcllib falha no handshake no Tcl 9;
  o smoke usou um cliente de socket cru.)
- Autenticador (TOTP por usuário, do Trails):
  - `GET /api/authenticator/pair` gera um segredo novo (texto e link
    `otpauth://`; sem QR de serviço externo, que receberia o segredo);
  - `POST /api/authenticator/pair {secret, code, current?}` grava quando o
    código é desse segredo; para trocar um que já existe, pede também um
    código do atual;
  - ligar o segundo fator encerra as sessões (regra do Trails): o SPA pede
    novo login.
- SPA:
  - login manda `otp` e só mostra o campo de código quando o servidor
    responde `otp: true`;
  - `expires_at` vem do token do Trails;
  - logout chama `POST /logout` (o Trails revoga as sessões; `/logout`
    entrou nas exceções de CSRF, com o `origin_check` valendo);
  - `alias` no modelo, no formulário e na lista de apps; `buildVars`
    passou a ser opcional;
  - API e websocket na mesma origem da página (antes `localhost:5151` fixo);
  - página do autenticador com o fluxo novo.
- Testes: `tests/logs.test` (8) e TOTP em `api.test`. Total 75/75. Frontend
  compilado (`fastLinkJS`); login conferido no Chromium headless.

### Instalador: pronto

- `deploy/package.sh`, `deploy/install.sh`, comando `swarm-adm` e unidade
  do systemd; ver `docs/instalacao.md`.
- Testado sem root, numa instalação de teste no scratchpad, com o banco de
  testes:
  - primeira instalação (para pedindo `DB_PASSWORD`, depois instala);
  - servidor em prod pelo `swarm-adm`: healthcheck, SPA e assets 200; API e
    websocket sem sessão dão 401;
  - atualização com dump;
  - rollback;
  - versão repetida recusada;
  - falha de migração sem tocar na release atual.
- Não testado: o caminho com root (useradd, chown e systemd).

## 13. Frontend (sbt 2)

- Scala 3.10.1, Scala.js 1.23.0, sbt 2.1.3 (`%%%` virou `%%`), sbt-bloop
  2.1.5 no `project/metals.sbt`.
- Plugin `livereload` (só sbt 1) trocado pelo `pagereload4s` 0.4.1 (sbt 2,
  no `~/.m2`). O `CopyJSPlugin` dele copia `main.js`/`main.js.map` para
  `backend/public/assets/js` a cada `fastLinkJS`/`fullLinkJS`
  (`moduleName := "main"`, `copyJSToPath`).
- Bug do pagereload4s 0.4.0: o `CopyJSPlugin` usava `trigger =
  allRequirements` e, sem `copyJSToPath`, o build não carregava. Corrigido na
  0.4.1 (`noTrigger`, sem commit no repositório do plugin, publicado com
  `sbt publishM2`); o frontend o liga com `enablePlugins(CopyJSPlugin)`. O
  `fastLinkJS` escreve em `target/out/sjs1/scala-3.10.1/main/main-fastopt/`
  e a cópia em `backend/public/assets/js` foi conferida (mesmo md5).

### Desenvolvimento

```sh
# backend (MySQL local; ADMIN_* cria o admin na primeira subida)
cd backend
DB_PASSWORD=... ADMIN_EMAIL=... ADMIN_PASSWORD=... LIVERELOAD=http://localhost:3000 ./app.tcl dev

# frontend
cd frontend
sbt
sbt:swarm-admin> pagereloadStart
sbt:swarm-admin> ~fastLinkJS
```

`LIVERELOAD` põe o script do pagereload4s na página do SPA e libera a
origem dele na CSP dessa página.
