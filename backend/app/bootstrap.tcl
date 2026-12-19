# Hooks of the application (see trails::on)

# once, before serving: the first admin, from ADMIN_EMAIL and ADMIN_PASSWORD
trails::on start {
  ::swarm::seed_admin
}

namespace eval ::swarm {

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
