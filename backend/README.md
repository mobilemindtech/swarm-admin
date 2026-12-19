# Swarm ADM: backend

The [Trails](https://github.com/mobilemindtech/trails) app of Swarm ADM.
See the [README of the project](../README.md) for setup, configuration,
the API and deployment.

```sh
tclp install          # dependencies into .tcl/
./app.tcl dev         # http://localhost:5151, restarts when a file changes
./app.tcl test        # the tests (database swarm_adm_test)
./app.tcl routes      # the routes
./app.tcl help
```

- `app/conf/application.yaml`: the configuration (values from environment variables)
- `app/domain`: models (Stack, App, AppBuild, Stat)
- `app/services`: the services, the Docker client (`docker.tcl`, FFI) and AWS (`aws.tcl`, SigV4)
- `app/handlers`: the API of the SPA (`api*.tcl`) and of the codebuild-app (`compat.tcl`)
- `app/controllers`: the SPA page and the websocket of logs (`LogsController`)
- `app/jobs`: `UpdateBuildingApps`, which refreshes running builds
- `app/migrations`: the tables
- `bin/`: `import-codebuild-app.tcl`, `aws-check.tcl`
- `tests/`: tcltest suites
