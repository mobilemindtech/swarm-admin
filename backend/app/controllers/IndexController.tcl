namespace import ::trails::controllers::Controller

namespace eval ::controllers {

  # The page of the SPA (Scala.js): GET / and the deep links of web.routes
  # (/app/*, /docker/*, /adm/*, /stats/*). The SPA's router does the rest.
  #
  # The files of the SPA get ?t=<mtime of main.js> instead of the filter
  # asset (and not ?v=, which the filter Leave of trails::assets reads):
  # until the fix of trails::assets is published, that filter hashes with
  # tcllib's sha2 -filename (~15 s for main.js, and a vwait in the middle
  # of the request). See docs/migracao-trails.md.
  #
  # swarm.livereload (LIVERELOAD=http://localhost:3000, in dev): the script
  # of pagereload4s (sbt pagereloadStart) on the page, and its origin in the
  # CSP of this page.
  oo::class create IndexController {
    Controller {}

    method index {req} {
      set reload [::swarm::cfg_or livereload ""]
      set resp [my render -view /index/index -model [dict create v [::swarm::spa_version] livereload $reload]]
      if {$reload ne ""} {
        set resp [::tfast::resp header $resp Content-Security-Policy [::swarm::csp_with $reload]]
      }
      return $resp
    }
  }
}

namespace eval ::swarm {
  proc spa_version {} {
    if {[catch {file mtime ./public/assets/js/main.js} v]} { return 0 }
    return $v
  }

  # The CSP of the security_headers middleware, with an origin in script-src
  # and its websocket (ws://...) in connect-src
  proc csp_with {origin} {
    set csp ""
    foreach mw [::trails::configs::config getdef web middlewares {}] {
      if {[lindex $mw 0] eq "security_headers"} {
        set csp [dict getdef [lrange $mw 1 end] csp ""]
      }
    }
    set ws [regsub {^http} $origin ws]
    set out {}
    foreach d [split $csp ";"] {
      set d [string trim $d]
      switch -glob -- $d {
        "script-src *" { append d " $origin" }
        "connect-src *" { append d " $ws" }
      }
      if {$d ne ""} { lappend out $d }
    }
    join $out "; "
  }
}
