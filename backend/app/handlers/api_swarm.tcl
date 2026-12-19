# /api/docker/* (the swarm), the builds in CodeBuild and the reports in S3
# (see web.routes). The actions answer CmdResult {error, messages} in data,
# also on errors (the terminal of the SPA shows the messages).

namespace eval ::api::docker {
  namespace path ::api

  proc svc {} { service DockerService }

  # CmdResult of an action: errors of dockerd, of the CLI or of AWS are
  # messages of an error
  proc cmd {body} {
    try {
      set r [uplevel 1 $body]
    } trap {SWARM CMD} {err opts} {
      set r [dict create error 1 messages [lindex [dict get $opts -errorcode] 2]]
    } trap {SWARM NOT_FOUND} {err} {
      set r [dict create error 1 messages [list $err]]
    } trap {DOCKER} {err} {
      set r [dict create error 1 messages [list "docker: $err"]]
    } trap {AWS} {err} {
      set r [dict create error 1 messages [list "aws: $err"]]
    }
    ok [::sjson::encode dict $r -tpl {error bool messages {list str}} -indent false]
  }

  variable ServiceTpl {id str name str image str replicas str ports str node str err str desiredState str currentState str}

  proc rows {rows} {
    variable ServiceTpl
    ok [::sjson::encode list $rows -tpl [list dict $ServiceTpl] -indent false]
  }

  proc service_ls {req} { guard { rows [[svc] services] } }
  proc service_ps {req} { guard { rows [[svc] tasks [req params $req id]] } }

  proc service_rm {req} { guard { cmd { [svc] service_rm [req params $req name] } } }
  proc service_update {req} { guard { cmd { [svc] service_update [req params $req name] } } }
  proc service_logs {req} { guard { cmd { [svc] service_logs_file [req params $req name] } } }

  proc stack_deploy {req} { guard { cmd { [svc] stack_deploy [req params $req name] } } }
  proc stack_rm {req} { guard { cmd { [svc] stack_rm [req params $req name] } } }

  # GET /download/logs/:file (the link of service_logs; the session cookie)
  proc download_log {req} {
    set name [req params $req file]
    if {![regexp {^[A-Za-z0-9_.-]+\.log$} $name]} { return [render -status 404 -text "not found"] }
    set path [file join [::swarm::cfg_or docker logs_dir ./var/logs] $name]
    if {![file isfile $path]} { return [render -status 404 -text "not found"] }
    set f [open $path rb]
    set data [read $f]
    close $f
    set resp [render -status 200 -text $data]
    set resp [resp header $resp Content-Type "text/plain; charset=utf-8"]
    resp header $resp Content-Disposition "attachment; filename=\"$name\""
  }
}

namespace eval ::api::build {
  namespace path ::api

  proc start {req} {
    guard { entity [[service AppBuildService] start [path_id $req]] 201 }
  }

  proc stop {req} {
    guard {
      set b [[service AppBuildService] stop [path_id $req]]
      if {$b eq ""} { return [not_found build] }
      entity $b
    }
  }

  # PUT /api/aws/build {id}: the state of CodeBuild
  proc refresh {req} {
    guard {
      set b [[service AppBuildService] refresh [body_id [input $req]]]
      if {$b eq ""} { return [not_found build] }
      entity $b
    }
  }
}

namespace eval ::api::stat {
  namespace path ::api

  proc content_of {req} {
    set svc [service StatService]
    set s [$svc get [path_id $req]]
    if {$s eq ""} {
      return -code error -errorcode {SWARM NOT_FOUND} "stats [req params $req id] not found"
    }
    try {
      $svc content $s
    } finally {
      $s destroy
    }
  }

  # The JSON of the report as it is in S3 (a list)
  proc report {req} {
    guard {
      set text [string trim [content_of $req]]
      if {$text eq ""} { set text {[]} }
      package require json
      if {![::json::validate $text]} { return [fail 502 "the report is not JSON"] }
      ok $text
    }
  }

  proc line_chart {req} {
    guard {
      ok [::sjson::encode list [[service StatService] line_chart [content_of $req]] \
        -tpl {dict {timestamp str label str value double total double}} -indent false]
    }
  }

  proc pie_chart {req} {
    guard {
      ok [::sjson::encode list [[service StatService] pie_chart [content_of $req]] \
        -tpl {dict {label str value double total double}} -indent false]
    }
  }
}
