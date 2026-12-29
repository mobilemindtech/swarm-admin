# The endpoints of the codebuild-app API (repositories/codebuild-app, to be
# turned off), with its paths and its JSON (no envelope), for the cloud4s CLI
# and the buildspecs of CodeBuild:
#
#   GET  /healthcheck                       ok
#   GET  /env                               export VAR=version of each app
#   GET  /env/:app_name                     the variables of the build
#   GET  /env/:app_name/:field              one of them
#   GET  /api/app/list                      [AppInfo]
#   GET  /api/app/info/:alias               AppInfo
#   GET  /api/app/version/current/:alias    AppVersion
#   GET  /api/app/version/increment/:alias  AppVersion (?redirect=/path)
#   GET  /api/app/version/decrement/:alias  AppVersion (?redirect=/path)
#   POST /api/app/update/alias              {from_alias, to_alias}
#   POST /api/app/update/codebuild-project-name  {alias, project_name}
#
# /healthcheck is public. /env* takes the token swarm.env_token (ENV_TOKEN),
# good for nothing else, or the credentials of /api/app/*:
#
#   curl -fsS -H "Authorization: Bearer $ENV_TOKEN" https://HOST/env/APP
#
# /api/app/* takes Basic auth with a user of this application
# (roles admin or cli, without TOTP: a user for the CLI), a Bearer token of
# a session or the fixed token swarm.api_token.
#
# During a build started by swarm-adm, /env/:app_name gives the version of
# the build in IMAGE_TAG (/env, of the deploys, keeps the version of the app).
#
# Field names: variable_name of the codebuild-app is stack_var_name ("none":
# not in /env), aws_code_build_project_name is aws_project_name.

namespace eval ::compat {

  proc service {} { ::trails::di::get AppService }

  proc json {status d tpl} {
    render -status $status -json [::sjson::encode dict $d -tpl $tpl -indent false]
  }

  proc fail {status message} {
    json $status [dict create error 1 message $message] {error bool message str}
  }

  # updated_at as the codebuild-app showed it (moment: DD/MM/YYYY HH:mm)
  proc last_update {datetime} {
    if {[catch {clock scan [string range $datetime 0 18] -format "%Y-%m-%d %H:%M:%S"} t]} {
      return ""
    }
    clock format $t -format "%d/%m/%Y %H:%M"
  }

  variable InfoTpl {
    id int alias str version_tag str last_update str
    aws_ecr_repository_name str aws_code_build_project_name str
  }

  # cloud4s reads every field as a String: never null
  proc info_of {app} {
    dict create \
      id [$app prop id] \
      alias [$app prop alias] \
      version_tag [$app prop version_tag] \
      last_update [last_update [$app prop updated_at]] \
      aws_ecr_repository_name [$app prop aws_ecr_repository_name] \
      aws_code_build_project_name [$app prop aws_project_name]
  }

  # ---- public

  proc healthcheck {req} {
    render -text ok
  }

  # ---- /env

  # enter of /env*: swarm.env_token, alone or as Bearer, else what
  # /api/app/* takes
  proc env_auth {req} {
    set token [::swarm::cfg_or env_token ""]
    set h [string trim [req header $req authorization]]
    regsub -nocase {^Bearer\s+} $h "" given
    if {$token ne "" && $given ne "" && [::trails::auth::crypto::equal $given $token]} {
      return $req
    }
    auth $req
  }

  # A value of a line export VAR=value: as it is when the shell takes it so,
  # else in single quotes (rows saved before the formats of App)
  proc shell_value {v} {
    if {[regexp {^[A-Za-z0-9_./:@%+=,~-]*$} $v]} { return $v }
    string cat ' [string map {' '\\''} $v] '
  }

  proc env_all {req} {
    set lines [list "#!/bin/bash\n"]
    set apps [[service] all]
    foreach app $apps {
      set var [$app prop stack_var_name]
      if {$var ne "none" && [regexp {^[A-Za-z_][A-Za-z0-9_]*$} $var]} {
        lappend lines "export $var=[shell_value [$app prop version_tag]]"
      }
      $app destroy
    }
    render -text "\n[join $lines \n]\n\n"
  }

  # The app of :app_name: the ECR repository (as the codebuild-app), else
  # the alias. Two apps with the repository: the oldest, as that one did
  proc app_of {name} {
    set apps [::domain::App find_all {aws_ecr_repository_name = :n} [dict create n $name] -orderby {id}]
    if {[llength $apps]} {
      foreach a [lrange $apps 1 end] { $a destroy }
      return [lindex $apps 0]
    }
    [service] by_alias $name
  }

  # IMAGE_TAG: during a build started here, its version (the app takes it
  # only when the build succeeds; a buildspec that reads /env/:app_name
  # must tag the image with the new one)
  proc image_tag {app} {
    set run [::domain::AppBuild find_all {app_id = :a and current_phase <> :c} \
      [dict create a [$app prop id] c COMPLETED] -orderby {id desc}]
    set tag [$app prop version_tag]
    if {[llength $run]} { set tag [[lindex $run 0] prop app_version_tag] }
    foreach b $run { $b destroy }
    return $tag
  }

  proc build_vars {app} {
    dict create \
      IMAGE_TAG [image_tag $app] \
      IMAGE_REPO_NAME [$app prop aws_ecr_repository_name] \
      AWS_DEFAULT_REGION [$app prop aws_region] \
      AWS_ACCOUNT_ID [$app prop aws_account_id] \
      CODE_BASE [$app prop code_base]
  }

  proc env_app {req} {
    set app [app_of [req params $req app_name]]
    if {$app eq ""} { return [render -status 404 -text "not found"] }
    try {
      set lines [list "#!/bin/bash\n"]
      dict for {k v} [build_vars $app] { lappend lines "export $k=[shell_value $v]" }
    } finally {
      $app destroy
    }
    render -text "\n[join $lines \n]\n\n"
  }

  proc env_field {req} {
    set app [app_of [req params $req app_name]]
    if {$app eq ""} { return [render -status 404 -text "not found"] }
    try {
      set value [dict getdef [build_vars $app] [req params $req field] not_found]
    } finally {
      $app destroy
    }
    render -text $value
  }

  # ---- authenticated

  # Successful Basic logins for some minutes (PBKDF2 costs ~0.5 s): the key
  # is an HMAC of user and password with a key of this interpreter. An entry
  # is good while the user is active with the same password, TOTP and
  # session_version (the state that signs the sessions)
  variable Cache {}
  variable CacheKey ""
  variable CacheTtl 300

  # Wrong Basic logins of an address in FailPeriod seconds: from FailLimit on,
  # 429 before the PBKDF2. The logins in the cache go on (behind a proxy, all
  # the clients have its address)
  variable FailLimit 20
  variable FailPeriod 60

  # The roles of the user; {} when the login is wrong. Error SWARM LIMIT
  # after too many wrong ones
  proc Cached {user pass remote} {
    variable Cache
    variable CacheKey
    variable CacheTtl
    variable FailLimit
    variable FailPeriod
    if {$CacheKey eq ""} { set CacheKey [::trails::auth::crypto::random_bytes 32] }
    set k [binary encode hex [::trails::auth::crypto::hmac sha256 $CacheKey "$user\0$pass"]]
    set now [clock seconds]
    dict for {ck v} $Cache {
      if {[lindex $v 0] < $now} { dict unset Cache $ck }
    }
    if {[dict exists $Cache $k]} {
      lassign [dict get $Cache $k] - id state
      set u [::trails::auth::get_user $id]
      if {$u ne ""} {
        try {
          if {[::trails::auth::active? $u] && [::trails::auth::State $u] eq $state} {
            return [::trails::auth::roles_of $u]
          }
        } finally {
          $u destroy
        }
      }
      dict unset Cache $k
    }
    set fails compat:fail:[binary encode hex $remote]
    if {[::trails::cache::get $fails 0] >= $FailLimit} {
      return -code error -errorcode {SWARM LIMIT} "too many wrong logins"
    }
    lassign [::trails::auth::login_user $user $pass] status u
    if {$status ne "ok"} {
      ::trails::cache::incr $fails 1 $FailPeriod
      return ""
    }
    set roles [::trails::auth::roles_of $u]
    dict set Cache $k [list [expr {$now + $CacheTtl}] [$u prop id] [::trails::auth::State $u]]
    $u destroy
    return $roles
  }

  proc forget_logins {} {
    variable Cache
    set Cache {}
  }

  # enter of /api/app/*
  proc auth {req} {
    set h [string trim [req header $req authorization]]
    if {[regexp -nocase {^Basic\s+(\S+)$} $h -> b64]} {
      if {![catch {encoding convertfrom utf-8 [binary decode base64 -strict $b64]} pair]
          && [set i [string first : $pair]] > 0} {
        set user [string range $pair 0 $i-1]
        try {
          set roles [Cached $user [string range $pair $i+1 end] [dict get $req remote]]
        } trap {SWARM LIMIT} {err} {
          variable FailPeriod
          return [resp header [fail 429 $err] Retry-After $FailPeriod]
        }
        if {[llength $roles]} {
          set req [req set $req user $user]
          set req [req set $req roles $roles]
        }
      }
    } elseif {$h ne ""} {
      # Bearer: a session (authenticated by trails) or swarm.api_token
      set req [::api::token_user $req]
    } else {
      # never the cookie of the SPA: these GETs change versions, and an
      # <img> of another site would send it
      set req [req set $req user ""]
    }
    if {[req get $req user] eq ""} {
      return [resp header [fail 401 Unauthorized] WWW-Authenticate {Basic realm="swarm-adm"}]
    }
    if {![llength [lmap r [req get $req roles] { if {$r in {admin cli api}} { set r } else continue }]]} {
      return [fail 403 Forbidden]
    }
    return $req
  }

  proc list_apps {req} {
    variable InfoTpl
    set apps [[service] all]
    set out {}
    foreach app $apps {
      lappend out [::sjson::encode dict [info_of $app] -tpl $InfoTpl -indent false]
      $app destroy
    }
    render -json "\[[join $out ,]\]"
  }

  proc app_info {req} {
    variable InfoTpl
    set alias [req params $req alias]
    set app [[service] by_alias $alias]
    if {$app eq ""} { return [fail 404 "alias $alias not found"] }
    try {
      json 200 [info_of $app] $InfoTpl
    } finally {
      $app destroy
    }
  }

  proc version_json {curr last at} {
    json 200 [dict create curr_version $curr last_version $last last_update [last_update $at]] \
      {curr_version str last_version str last_update str}
  }

  proc version_current {req} {
    set alias [req params $req alias]
    set app [[service] by_alias $alias]
    if {$app eq ""} { return [fail 404 "alias $alias not found"] }
    try {
      set v [$app prop version_tag]
      version_json $v $v [$app prop updated_at]
    } finally {
      $app destroy
    }
  }

  proc version_increment {req} { Step $req 1 }
  proc version_decrement {req} { Step $req -1 }

  proc Step {req delta} {
    set alias [req params $req alias]
    try {
      set r [[service] step_version $alias $delta]
    } trap {SWARM VERSION} {err} {
      return [fail 422 $err]
    } trap {TRAILS VALIDATION} {err} {
      return [fail 422 $err]
    }
    if {$r eq ""} { return [fail 404 "alias $alias not found"] }
    lassign $r app previous previous_at
    set curr [$app prop version_tag]
    $app destroy
    # the forms of the old page: only a path of this site (no open redirect)
    set to [req query $req redirect]
    if {$to ne ""} {
      if {[string match /* $to] && ![string match //* $to] && ![string match {*\\*} $to]} {
        return [redirect $to 302]
      }
      return [fail 400 "redirect: a path of this site"]
    }
    version_json $curr $previous $previous_at
  }

  proc body {req} {
    set d [req json $req]
    if {[llength $d] % 2} { ::tfast::http::status_error 400 "a JSON object is expected" }
    return $d
  }

  proc rows_json {n} {
    json 200 [dict create status success rows_affected $n] {status str rows_affected int}
  }

  proc update_alias {req} {
    try {
      set d [body $req]
      set from [string trim [dict getdef $d from_alias ""]]
      set to [string trim [dict getdef $d to_alias ""]]
      if {$from eq "" || $to eq ""} { return [fail 400 "from_alias and to_alias are required"] }
      rows_json [[service] rename_alias $from $to]
    } trap {TRAILS VALIDATION} {err} {
      fail 422 $err
    } trap {TFAST STATUS} {err opts} {
      fail [lindex [dict get $opts -errorcode] 2] $err
    }
  }

  proc update_project_name {req} {
    try {
      set d [body $req]
      set alias [string trim [dict getdef $d alias ""]]
      set name [string trim [dict getdef $d project_name ""]]
      if {$alias eq "" || $name eq ""} { return [fail 400 "alias and project_name are required"] }
      rows_json [[service] set_project_name $alias $name]
    } trap {TRAILS VALIDATION} {err} {
      fail 422 $err
    } trap {TFAST STATUS} {err opts} {
      fail [lindex [dict get $opts -errorcode] 2] $err
    }
  }
}
