# Instalação e atualização

Arquivos em `deploy/`:

- `package.sh` monta a release;
- `install.sh` instala ou atualiza;
- `swarm-adm` é o comando de administração no servidor;
- `swarm-adm.service` é a unidade do systemd;
- `env.example` é o modelo da configuração.

## Requisitos no servidor

- Tcl 9 (`tclsh9.0`) com os pacotes `tjit`, `Thread`, `logger`, `yaml`,
  `json`, `tdbc`, `tdbc::mysql`, `http` e `tls`. O instalador confere.
  Os pacotes do Trails vão dentro da release (`.tcl/`).
- MySQL/MariaDB com o banco e o usuário criados; as tabelas são criadas pelo
  instalador.
- Docker (o socket e o CLI: `stack deploy` e `docker login` usam o CLI).
- `curl` (checagem do `/healthcheck`) e `mysqldump` (dump antes de migrar).
- Credenciais da AWS: role da instância (IMDSv2), chaves no `.env` ou
  `/var/lib/swarm-adm/.aws/credentials` (ver `docs/aws-iam.md`).

## Gerar a release (máquina de desenvolvimento)

```sh
deploy/package.sh                 # sbt fullLinkJS + backend
deploy/package.sh --skip-frontend # usa o main.js já compilado
```

Saída: `dist/swarm-adm-<data>-<commit>.tar.gz` e o `.sha256`. Com
alterações não commitadas, a versão termina em `-dirty`.

## Primeira instalação

```sh
scp dist/swarm-adm-*.tar.gz* servidor:
tar xzf swarm-adm-<versão>.tar.gz
sudo ./swarm-adm-<versão>/deploy/install.sh swarm-adm-<versão>.tar.gz
```

A primeira execução:

- cria o usuário `swarm-adm` (no grupo `docker`) e os diretórios;
- gera `/etc/swarm-adm/swarm-adm.env` com um `AUTH_SECRET` e um `ENV_TOKEN` novos;
- para, pedindo o `DB_PASSWORD`.

Preencha o arquivo e rode de novo. Depois:

```sh
sudo swarm-adm user add admin@empresa.com -roles admin  # usuário do SPA
sudo swarm-adm user add cloud4s -roles cli              # usuário do cloud4s
sudo swarm-adm aws-check -project <projeto do codebuild>
sudo swarm-adm import -json dump.json -dry-run          # depois sem -dry-run
```

Coloque um proxy com HTTPS (nginx, caddy) na frente, com `HOST=127.0.0.1`,
`SECURE_COOKIE=true` e `BASE_URL` no endereço público. O proxy precisa repassar o
upgrade do websocket em `/ws`.

## Atualizar

O mesmo comando, com a release nova:

```sh
sudo ./swarm-adm-<versão>/deploy/install.sh swarm-adm-<versão>.tar.gz
```

1. copia a release para `/opt/swarm-adm/releases/<versão>`;
2. faz o dump do banco em `/var/lib/swarm-adm/backups` (guarda os 10 últimos;
   `--no-backup` pula);
3. aplica as migrations da release nova. Se falhar, a atual não muda;
4. aponta `/opt/swarm-adm/current` para a nova e reinicia o serviço;
5. espera o `/healthcheck` por 40 s. Sem resposta, volta para a release
   anterior. As migrations ficam aplicadas; o dump do passo 2 as desfaz;
6. mantém as 5 últimas releases (`--keep N`).

O instalador avisa quando a release traz uma chave nova no `env.example`
que o `.env` não tem.

**`/env*` agora pede um token.** Numa instalação que já existia, antes de
atualizar:

1. ponha `ENV_TOKEN=<saída de openssl rand -hex 32>` em
   `/etc/swarm-adm/swarm-adm.env`;
2. guarde o mesmo valor no Secrets Manager ou no Parameter Store e exponha-o
   ao projeto do CodeBuild como `ENV_TOKEN`;
3. nos buildspecs e scripts de deploy, troque o `curl .../env/APP` por
   `curl -fsS -H "Authorization: Bearer $ENV_TOKEN" .../env/APP`. O header a
   mais não atrapalha a versão antiga, então isso pode ser feito antes.

O SPA, `/ws` e `/download/logs` pedem o papel `admin`.

## No dia a dia

```sh
swarm-adm status | restart | logs
swarm-adm version | releases
sudo swarm-adm rollback            # volta para a release anterior (o banco não)
sudo swarm-adm migrate status
sudo swarm-adm user list | passwd NOME | totp NOME -off | disable NOME
sudo swarm-adm app routes prod     # qualquer comando do ./app.tcl
```

## Locais

| caminho | conteúdo |
|---|---|
| `/opt/swarm-adm/releases/<versão>` | releases (somente leitura para o serviço) |
| `/opt/swarm-adm/current` | link para a release ativa |
| `/etc/swarm-adm/swarm-adm.env` | configuração (root:swarm-adm, 640) |
| `/var/lib/swarm-adm/{stacks,logs,backups}` | arquivos do stack deploy, logs baixados, dumps |
| `/var/lib/swarm-adm/.docker` | credenciais do `docker login` no ECR |
| `/usr/local/bin/swarm-adm` | comando de administração |

Os diretórios podem ser trocados com `SWARM_ADM_HOME`, `SWARM_ADM_ETC`,
`SWARM_ADM_DATA`, `SWARM_ADM_USER` e `SWARM_ADM_BIN` na instalação. Sem root,
com `--no-systemd` e `SWARM_ADM_USER` igual ao usuário atual, dá para fazer uma
instalação de teste num diretório qualquer.

Segurança: o grupo `docker` equivale a root no host. As restrições da
unidade (`ProtectSystem`, release somente leitura) evitam acidentes; não
protegem contra quem controla o processo.

## Desinstalar

```sh
sudo systemctl disable --now swarm-adm
sudo rm /etc/systemd/system/swarm-adm.service /usr/local/bin/swarm-adm
sudo rm -r /opt/swarm-adm      # /etc/swarm-adm e /var/lib/swarm-adm têm config e dumps
```
