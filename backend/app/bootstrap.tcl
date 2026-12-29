# Hooks of the application (see trails::on)

# once, before serving: the first admin, from ADMIN_EMAIL and ADMIN_PASSWORD
trails::on start {
  ::swarm::seed_admin
}

namespace eval ::swarm {

  # Wrong TOTP codes count for the lockout of the username (auth.lockout),
  # as wrong passwords: Trails counts only these, and a stolen password would
  # leave the code to be guessed. No code is the first step of the login of
  # the SPA: not counted
  proc count_wrong_otp {cmd code result op} {
    lassign $cmd - username - otp
    if {$code == 0 && $result eq {error otp} && $otp ne ""} {
      ::trails::auth::account::failed $username
    }
  }
  if {![llength [trace info execution ::trails::auth::login_user]]} {
    trace add execution ::trails::auth::login_user leave ::swarm::count_wrong_otp
  }

  # A value of the swarm section of application.yaml
  proc cfg {args} {
    ::trails::configs::config get swarm {*}$args
  }

  # A value of the swarm section, or the default when it is missing or empty
  proc cfg_or {args} {
    set default [lindex $args end]
    set keys [lrange $args 0 end-1]
    if {![::trails::configs::config exists swarm {*}$keys]} { return $default }
    set v [::trails::configs::config get swarm {*}$keys]
    expr {$v eq "" ? $default : $v}
  }

  proc seed_admin {} {
    if {![info exists ::env(ADMIN_EMAIL)] || ![info exists ::env(ADMIN_PASSWORD)]} return
    if {[::domain::User exists {lower(username) = lower(:u)} [dict create u $::env(ADMIN_EMAIL)]]} return
    [::trails::auth::create_user $::env(ADMIN_EMAIL) $::env(ADMIN_PASSWORD) admin \
       [dict create name Admin created_at [clock seconds]]] destroy
    ${::trails::app::log}::info "swarm: admin $::env(ADMIN_EMAIL) created"
  }
}
