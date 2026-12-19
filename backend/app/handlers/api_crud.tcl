# The CRUDs of the SPA under /api (see web.routes): the paths and bodies of
# frontend/src/main/scala/com/swarm/api (PUT and DELETE take the id in the
# body, as the old backend did)

namespace eval ::api::stack {
  namespace path ::api

  proc all {req} {
    guard { entities [[service StackService] all] }
  }

  proc get {req} {
    guard {
      set s [[service StackService] get [path_id $req]]
      if {$s eq ""} { return [not_found stack] }
      entity $s
    }
  }

  proc save {req} {
    guard {
      entity [[service StackService] add [from_json ::domain::Stack [input $req]]] 201
    }
  }

  proc change {req} {
    guard {
      set data [input $req]
      set s [[service StackService] change [body_id $data] [from_json ::domain::Stack $data]]
      if {$s eq ""} { return [not_found stack] }
      entity $s
    }
  }

  proc delete {req} {
    guard {
      if {![[service StackService] remove [body_id [input $req]]]} { return [not_found stack] }
      ok
    }
  }
}

namespace eval ::api::app {
  namespace path ::api

  proc all {req} {
    guard { entities [[service AppService] all] }
  }

  proc get {req} {
    guard {
      set a [[service AppService] get [path_id $req]]
      if {$a eq ""} { return [not_found app] }
      entity $a
    }
  }

  proc save {req} {
    guard {
      entity [[service AppService] add [from_json ::domain::App [input $req]]] 201
    }
  }

  proc change {req} {
    guard {
      set data [input $req]
      set a [[service AppService] change [body_id $data] [from_json ::domain::App $data]]
      if {$a eq ""} { return [not_found app] }
      entity $a
    }
  }

  proc delete {req} {
    guard {
      if {![[service AppService] remove [body_id [input $req]]]} { return [not_found app] }
      ok
    }
  }

  proc clone {req} {
    guard {
      set a [[service AppService] clone [path_id $req]]
      if {$a eq ""} { return [not_found app] }
      entity $a 201
    }
  }
}

namespace eval ::api::build {
  namespace path ::api

  proc all {req} {
    guard { entities [[service AppBuildService] of_app [path_id $req]] }
  }

  proc get {req} {
    guard {
      set b [[service AppBuildService] get [path_id $req]]
      if {$b eq ""} { return [not_found build] }
      entity $b
    }
  }

  proc delete {req} {
    guard {
      if {![[service AppBuildService] delete [body_id [input $req]]]} { return [not_found build] }
      ok
    }
  }

}

namespace eval ::api::stat {
  namespace path ::api

  proc all {req} {
    guard { entities [[service StatService] all] }
  }

  proc get {req} {
    guard {
      set s [[service StatService] get [path_id $req]]
      if {$s eq ""} { return [not_found stats] }
      entity $s
    }
  }

  proc save {req} {
    guard {
      entity [[service StatService] add [from_json ::domain::Stat [input $req]]] 201
    }
  }

  proc change {req} {
    guard {
      set data [input $req]
      set s [[service StatService] change [body_id $data] [from_json ::domain::Stat $data]]
      if {$s eq ""} { return [not_found stats] }
      entity $s
    }
  }

  proc delete {req} {
    guard {
      if {![[service StatService] delete [body_id [input $req]]]} { return [not_found stats] }
      ok
    }
  }

  # POST /api/stats/feed?table=stats_x&columns=a,b with [{a:..,b:..}, ...]
  proc feed {req} {
    guard {
      set rows [req json $req]
      set n [[service StatService] feed [req query $req table] [req query $req columns] $rows]
      ok $n
    }
  }

}

namespace eval ::api::auth {
  namespace path ::api

  # The user of the request (session or Bearer); "" for the fixed token
  proc user_of {req} {
    set name [req get $req user]
    if {$name eq "" || $name eq "api-token"} { return "" }
    ::domain::User find {username = :u} [dict create u $name]
  }

  # GET /api/authenticator/enabled: does the user have TOTP?
  proc enabled {req} {
    guard {
      set u [user_of $req]
      set on 0
      if {$u ne ""} {
        set on [expr {[$u prop totp_secret] ne ""}]
        $u destroy
      }
      ok [expr {$on ? "true" : "false"}]
    }
  }

  # GET /api/authenticator/pair: a new secret and its otpauth:// URI (for
  # the authenticator app), not saved yet. No QR by an outside service: the
  # secret would go to it
  proc pair {req} {
    guard {
      set u [user_of $req]
      if {$u eq ""} { return [fail 403 "only users of a session"] }
      set name [$u prop username]
      set on [expr {[$u prop totp_secret] ne ""}]
      $u destroy
      set secret [::trails::auth::totp::secret]
      ok [::sjson::encode dict [dict create secret $secret \
        uri [::trails::auth::totp::uri $secret $name swarm-adm] enabled $on] \
        -tpl {secret str uri str enabled bool} -indent false]
    }
  }

  # POST /api/authenticator/pair {secret, code, current?}: saves the secret
  # when code is of it; replacing a secret also asks a code of the old one
  # (a stolen token cannot take the second factor)
  proc confirm {req} {
    guard {
      set d [input $req]
      set secret [string trim [dict getdef $d secret ""]]
      set code [dict getdef $d code ""]
      if {![regexp {^[A-Z2-7]{16,}$} $secret]} { return [fail 400 "invalid secret"] }
      set u [user_of $req]
      if {$u eq ""} { return [fail 403 "only users of a session"] }
      try {
        set old [$u prop totp_secret]
        if {$old ne "" && ![::trails::auth::totp::verify $old [dict getdef $d current ""]]} {
          return [fail 422 "the code of the current authenticator is wrong" {current "wrong code"}]
        }
        set step [::trails::auth::totp::step_of $secret $code]
        if {$step eq ""} {
          return [fail 422 "wrong code: check the time of the phone" {code "wrong code"}]
        }
        $u prop totp_secret $secret
        if {[::trails::auth::has_field totp_step]} { $u prop totp_step $step }
        $u save
      } finally {
        $u destroy
      }
      ok true
    }
  }
}
