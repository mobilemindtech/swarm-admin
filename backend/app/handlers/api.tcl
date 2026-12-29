# Support of the JSON API of the SPA (/api in web.routes): the answers in
# the format the SPA reads (ApiServer.ApiResult of the frontend):
#
#   {"error": false, "messages": [], "data": ...}
#   {"error": true, "message": "...", "errors": {"field": "..."}}

namespace eval ::api {

  proc service {name} { ::trails::di::get $name }

  # ---- answers

  # data: JSON text (an entity, a list...); "" for no data
  proc ok {{data ""} {status 200}} {
    set body {{"error":false,"messages":[]}}
    if {$data ne ""} {
      set body "\{\"error\":false,\"messages\":\[\],\"data\":$data\}"
    }
    render -status $status -json $body
  }

  proc entity {e {status 200}} {
    try {
      ok [$e to_json_string] $status
    } finally {
      $e destroy
    }
  }

  proc entities {list} {
    try {
      ok [::trails::domain::list_to_json $list]
    } finally {
      foreach e $list { $e destroy }
    }
  }

  proc fail {status message {errors {}}} {
    set d [dict create error 1 message $message]
    set tpl {error bool message str}
    if {[dict size $errors]} {
      dict set d errors $errors
      dict set tpl errors {dict {}}
    }
    render -status $status -json [::sjson::encode dict $d -tpl $tpl -indent false]
  }

  proc not_found {what} { fail 404 "$what not found" }

  # Runs the body of a handler in the caller: validation errors give 422,
  # a bad version 422, any other error 500 (the detail only in the log, with
  # the id of the request, which the answer has)
  proc guard {body} {
    try {
      uplevel 1 $body
    } trap {TRAILS VALIDATION} {err opts} {
      fail 422 $err [lindex [dict get $opts -errorcode] 2]
    } trap {SWARM VERSION} {err} {
      fail 422 $err
    } trap {SWARM NOT_FOUND} {err} {
      fail 404 $err
    } trap {DOCKER} {err opts} {
      fail 502 "docker: $err"
    } trap {AWS} {err opts} {
      fail 502 "aws: $err"
    } trap {TFAST STATUS} {err opts} {
      fail [lindex [dict get $opts -errorcode] 2] $err
    } on error {err opts} {
      set id [uplevel 1 {expr {[info exists req] ? [req get $req request_id] : ""}}]
      ${::trails::app::log}::error "api [lindex [info level -1] 0] ($id): [dict get $opts -errorinfo]"
      fail 500 "internal error ($id)"
    }
  }

  # ---- requests

  # The body (JSON object) as a dict
  proc input {req} {
    set d [req json $req]
    if {[llength $d] % 2} { status_error 400 "a JSON object is expected" }
    return $d
  }

  # The fields of a model from the JSON names of its fields (the SPA sends
  # what it reads): bool true/false -> 1/0, null -> ""
  proc from_json {cls data} {
    set out [dict create]
    dict for {field defs} [[$cls domain] fields] {
      set jsondef [lindex $defs 1]
      if {$jsondef eq ""} continue
      lassign $jsondef _ name type
      if {![dict exists $data $name]} continue
      set v [dict get $data $name]
      if {$v eq "null"} { set v "" }
      if {$type in {bool boolean} && $v ne ""} {
        set v [expr {[string is true -strict $v] ? 1 : 0}]
      }
      dict set out $field $v
    }
    return $out
  }

  # The id of the path (:id) or of the body ({"id": N})
  proc path_id {req} {
    set id [req param $req id]
    if {![string is integer -strict $id]} { status_error 400 "invalid id" }
    return $id
  }

  proc body_id {data} {
    set id [dict getdef $data id ""]
    if {![string is integer -strict $id]} { status_error 400 "the id is required" }
    return $id
  }

  proc status_error {status message} {
    ::tfast::http::status_error $status $message
  }

  # ---- filters of /api

  # The request with the user of the fixed token of scripts (swarm.api_token,
  # the "tokens.api" of the old backend) in Authorization, alone or as Bearer
  proc token_user {req} {
    set token [::swarm::cfg_or api_token ""]
    set h [string trim [req header $req authorization]]
    regsub -nocase {^Bearer\s+} $h "" h
    if {$token ne "" && $h ne "" && [::trails::auth::crypto::equal $h $token]} {
      set req [req set $req user api-token]
      set req [req set $req roles {admin api}]
    }
    return $req
  }

  # enter of /api: a session, Bearer or the fixed token; without a user,
  # 401 in JSON here (the roles of the route answer in text, and a
  # middleware that ends the request skips the leave)
  proc token {req} {
    # never the cookie alone: GETs of the SPA change the swarm (rm, deploy,
    # build), and an <img> of another site would send it. The SPA always
    # sends Authorization: Bearer
    if {[string trim [req header $req authorization]] eq ""} {
      set req [req set $req user ""]
    }
    set req [token_user $req]
    if {[req get $req user] eq ""} {
      return [resp header [fail 401 Unauthorized] WWW-Authenticate Bearer]
    }
    # the roles of the route, here for the 403 in JSON
    if {![::trails::auth::check $req {admin api}]} { return [fail 403 Forbidden] }
    return $req
  }

  # leave: 401, 403 and the 4xx/5xx of tfast in text become the JSON of
  # the SPA
  proc json_errors {req resp} {
    set status [dict get $resp status]
    if {$status < 400 || [string match *json* [dict getdef $resp ctype ""]]} {
      return $resp
    }
    set msg [string trim [dict getdef $resp body ""]]
    if {$msg eq ""} { set msg [dict getdef [::tfast::http::get_codes] $status Error] }
    set out [fail $status $msg]
    foreach {k v} [dict getdef $resp headers {}] {
      if {[string tolower $k] in {www-authenticate retry-after}} {
        set out [resp header $out $k $v]
      }
    }
    return $out
  }
}
