# Swarm ADM

A web admin for a Docker Swarm cluster and its AWS CodeBuild pipeline:

- **Swarm**: list services and their tasks, follow and download service logs,
  force-update or remove services, deploy and remove stacks.
- **Stacks**: keep the compose files (`docker stack deploy`) in the database
  and edit them in the browser.
- **Builds**: one app per CodeBuild project. Start and stop builds, follow
  their CloudWatch logs live, and keep the image version of every app.
- **Versions for the CLI**: the API of the old `codebuild-app`, so the
  [cloud4s](https://github.com/mobilemindtech/cloud4s) CLI and the buildspecs
  keep working unchanged.
- **Stats**: reports and charts from S3 files or `stats_*` tables.

The backend is a [Trails](https://github.com/mobilemindtech/trails) app
(Tcl 9). The frontend is a Scala.js SPA built with Laminar.

```
backend/    Trails app: API, websocket, jobs; serves the SPA
frontend/   Scala.js SPA (sbt); the build writes backend/public/assets/js/main.js
deploy/     release package, installer/updater, systemd unit, swarm-adm command
docs/       migration notes, AWS IAM user, installation (in Portuguese)
spikes/     the first tests of the Docker socket (FFI) and of AWS SigV4
```

## How it works

- **Docker**: the backend calls the Docker Engine API over the Unix socket
  (`/var/run/docker.sock`). It opens the socket through the tjit FFI and
  reads plain HTTP. Only `docker stack deploy` and `docker login` use the
  `docker` CLI.
- **AWS**: the backend calls the HTTP APIs directly and signs each request
  with SigV4: CodeBuild, CloudWatch Logs, ECR and S3. It does not use the
  `aws` CLI.
  - Credentials come, in this order, from the environment, from
    `~/.aws/credentials` or from the EC2 instance role (IMDSv2).
  - TLS checks the certificate chain and the host name.
- **Builds**: a build gets the next version of its app (`1.09` → `1.10`)
  as `IMAGE_TAG`, plus the variables of the app's stack and its own
  build variables.
  - The `UpdateBuildingApps` job refreshes the running builds every 30 s.
  - When a build succeeds, its version becomes the version of the app.
- **Logs**: the SPA follows logs through the websocket at `/ws`: Docker
  service logs, and CloudWatch logs of a build until it ends.

## Requirements

- Tcl 9 (`tclsh9.0`) with `tjit`, `Thread`, `logger`, `yaml`, `json`, `tdbc`,
  `tdbc::mysql`, `http` and `tls`; OpenSSL's `libcrypto`.
- MySQL or MariaDB.
- Docker with Swarm mode on. Run it on a manager node: the Swarm API only
  answers there.
- Frontend: JDK 17+ and sbt 2.1.3 (Scala 3.10.1, Scala.js 1.23.0).
- [tclp](https://github.com/mobilemindtech/tclp) to install the Tcl dependencies
  (Trails, tfast, tcldb, sjson...) into `backend/.tcl`.

## Development

### Backend

```sh
cd backend
tclp install                        # dependencies into .tcl/
export DB_PASSWORD=...              # database swarm_adm_dev on 127.0.0.1, user root
ADMIN_EMAIL=me@example.com ADMIN_PASSWORD=change-me ./app.tcl dev
```

- `./app.tcl dev` serves at http://localhost:5151 and restarts when a file
  changes.
- In dev, the migrations run on start.
- `ADMIN_EMAIL`/`ADMIN_PASSWORD` create the first admin when that user does
  not exist yet.

Other commands:

```sh
./app.tcl routes                    # the routes
./app.tcl migrate dev status        # migrations (also: rollback N)
./app.tcl user dev add cloud4s -roles cli   # users (asks the password); also list, passwd, totp...
./app.tcl help
```

### Frontend

```sh
cd frontend
sbt pagereloadStart "~fastLinkJS"   # rebuilds main.js and reloads the page
```

The build copies `main.js` into `backend/public/assets/js/`, and the
backend serves the page. To have the page reload itself, start the
backend with `LIVERELOAD=http://localhost:3000`. That adds the script of
[pagereload4s](https://github.com/mobilemindtech/scalajs-livereload) to the
page.

For a production build, use `sbt fullLinkJS`.

### Tests

```sh
cd backend
DB_PASSWORD=... ./app.tcl test               # database swarm_adm_test
DB_PASSWORD=... ./app.tcl test -file api.test
```

The tests do not call AWS or touch Docker services:

- AWS is replaced by stubs;
- the Docker tests only read from the local daemon.

`bin/aws-check.tcl` is a read-only check of the real AWS account:
credentials, CodeBuild, ECR and optionally S3.

## Configuration

`backend/app/conf/application.yaml`, with values from environment
variables:

| variable | default | |
|---|---|---|
| `PORT`, `HOST`, `WORKERS` | `5151`, `0.0.0.0`, `2` | HTTP server |
| `DB_HOST`, `DB_PORT`, `DB_NAME`, `DB_USER`, `DB_PASSWORD` | see the yaml | MySQL, per environment |
| `AUTH_SECRET` | (required in prod) | signs sessions, tokens and CSRF |
| `AUTH_MAX_AGE` | `43200` | session length, seconds |
| `SECURE_COOKIE` | `false` | `true` behind HTTPS |
| `BASE_URL` | `http://localhost:5151` | public address |
| `API_TOKEN` | empty (off) | fixed token for scripts |
| `ENV_TOKEN` | empty (off) | token of the buildspecs, only for `/env*` |
| `DOCKER_SOCKET` | `/var/run/docker.sock` | |
| `DOCKER_API_VERSION` | `v1.47` | |
| `DOCKER_STACKS_DIR`, `DOCKER_LOGS_DIR` | `./var/stacks`, `./var/logs` | compose files of deploys, downloaded logs |
| `AWS_REGION`, `AWS_ACCOUNT_ID` | `us-east-1`, empty | `AWS_ACCOUNT_ID` turns on the ECR login before a stack deploy |
| `LOG_LEVEL` | `info` | |

The permissions of the AWS user or role are in [docs/aws-iam.md](docs/aws-iam.md).

## Authentication

- **The SPA** logs in with `POST /login`, which returns `{token, user, roles}`.
  - Calls to `/api/*` send `Authorization: Bearer <token>`.
  - The websocket uses the session cookie.
  - Users can turn on an authenticator (TOTP) on the *Authenticator* page.
    Once it is on, the login also asks for its code.
- `/api/*`, the websocket and the log files need the role `admin`.
- **Scripts** can use the fixed `API_TOKEN` (`Authorization: <token>`).
- **The cloud4s API** (`/api/app/*`) accepts HTTP Basic or Bearer, for users
  with the role `admin`, `cli` or `api`.
- **`/env*`** takes `ENV_TOKEN`, or the credentials of `/api/app/*`. The
  buildspecs call it during builds:
  `curl -fsS -H "Authorization: Bearer $ENV_TOKEN" https://HOST/env/APP`.
- **Public routes:** only `/healthcheck`.

## API

The SPA's API answers with `{data, error, message, errors}`.

| | routes |
|---|---|
| stacks | `GET/POST/PUT/DELETE /api/stack`, `GET /api/stack/:id` |
| apps | `GET/POST/PUT/DELETE /api/aws/codebuild/app`, `GET .../app/:id`, `GET .../app/clone/:id` |
| builds | `GET /api/aws/build/list/:app_id`, `GET /api/aws/build/:id`, `GET /api/aws/build/start/:app_id`, `GET /api/aws/build/stop/:id`, `PUT /api/aws/build` (refresh), `DELETE /api/aws/build` |
| services | `GET /api/docker/service/ls`, `ps/:id`, `rm/:name`, `update/:name`, `logs/get/:name` |
| stacks (swarm) | `GET /api/docker/stack/deploy/:name`, `GET /api/docker/stack/rm/:name` |
| stats | `GET/POST/PUT/DELETE /api/stats`, `GET /api/stats/:id`, `POST /api/stats/feed`, `GET /api/stats/{report,line-chart,pie-chart}/:id` |
| authenticator | `GET /api/authenticator/enabled`, `GET/POST /api/authenticator/pair` |
| logs file | `GET /download/logs/:file` |

### Compatibility with codebuild-app (cloud4s and buildspecs)

| route | answer |
|---|---|
| `GET /healthcheck` | `ok` |
| `GET /env` | a shell script with the versions of all apps (`export STACK_VAR=version`), for the deploys |
| `GET /env/:app_name` | the variables of an app's build (`IMAGE_TAG`, stack variables, build variables) |
| `GET /env/:app_name/:field` | one of them |
| `GET /api/app/list` | `[{id, alias, version_tag, last_update, aws_ecr_repository_name, aws_code_build_project_name}]` |
| `GET /api/app/info/:alias` | one app |
| `GET /api/app/version/{current,increment,decrement}/:alias` | `{curr_version, last_version, last_update}` |
| `POST /api/app/update/alias` | rename an alias |
| `POST /api/app/update/codebuild-project-name` | set the CodeBuild project of an app |

While a build started by Swarm ADM is running, `/env/:app_name` returns the
new version in `IMAGE_TAG`. A buildspec that reads it tags the image with
the version being built.

### Websocket (`/ws`)

The client and the server exchange JSON messages `{msgType, msg}`:

| client sends | server answers |
|---|---|
| `logStart` `{serviceName, tail}` | Docker log lines of the service, as they come |
| `logStop` | stops the stream |
| `awsLogsStreamStart` `{id}` (build id) | CloudWatch events of the build, until it ends (`stopped`) |
| `awsLogsStreamStop` | stops the stream |

The upgrade needs a logged-in session and refuses other origins.

## Deployment

```sh
deploy/package.sh                   # dist/swarm-adm-<date>-<commit>.tar.gz
# on the server:
tar xzf swarm-adm-<version>.tar.gz
sudo ./swarm-adm-<version>/deploy/install.sh swarm-adm-<version>.tar.gz
```

The same command installs the first time and updates later.

- **First install:** creates the user `swarm-adm` (group `docker`), the
  directories, a systemd unit and `/etc/swarm-adm/swarm-adm.env` with a
  random `AUTH_SECRET`. It then stops so you can fill in the database
  settings; run it again after that.
- **Update:**
  1. dumps the database;
  2. runs the migrations of the new release;
  3. switches `/opt/swarm-adm/current` to it and restarts the service;
  4. waits for `/healthcheck`, and goes back to the previous release if
     there is no answer.

Day to day:

```sh
sudo swarm-adm user add admin@example.com -roles admin
sudo swarm-adm user add cloud4s -roles cli
sudo swarm-adm aws-check -project <codebuild project>
sudo swarm-adm import -json codebuild-app.json -dry-run   # data of the old codebuild-app
swarm-adm status | restart | logs | version | releases
sudo swarm-adm rollback
```

Put an HTTPS proxy in front of it, with `HOST=127.0.0.1` and
`SECURE_COOKIE=true`. The proxy must pass the websocket upgrade on `/ws`.

Full guide (Portuguese): [docs/instalacao.md](docs/instalacao.md).

### Security notes

- Access to the Docker socket is root on the host. Treat the
  `swarm-adm` user, and the server, accordingly.
- Give the buildspecs `ENV_TOKEN` (from Secrets Manager or Parameter Store),
  never `API_TOKEN`: that one can deploy stacks.
