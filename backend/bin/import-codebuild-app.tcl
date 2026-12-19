#!/usr/bin/env tclsh9.0
# Imports the apps of the codebuild-app (its MySQL table apps, or a JSON
# export of it) into this application. See docs/migracao-trails.md.
#
#   bin/import-codebuild-app.tcl ?-env dev|prod? ?-dry-run?
#       (-json FILE | -host H ?-port 3306? -db NAME -user U)
#       ?-stack ALIAS=STACK ...? ?-default-stack STACK?
#
# The password of the codebuild-app database comes from CODEBUILD_DB_PASSWORD
# (never an argument: it would be in the list of processes). -json FILE: a
# JSON array with the rows of apps (SELECT * FROM apps exported as JSON).
# Nothing is written when there is an error, and with -dry-run.

cd [file dirname [file dirname [file normalize [info script]]]]
if {[file exists deps.tcl]} { source deps.tcl }
set local [file normalize ./.tcl]
set ::auto_path [linsert [lsearch -all -inline -not -exact $::auto_path $local] 0 $local]
package require trails

proc usage {{msg ""}} {
  if {$msg ne ""} { puts stderr "error: $msg\n" }
  puts stderr [string trim [join [lrange [split [read [set f [open [info script]]]] \n] 1 11] \n]]
  close $f
  exit 2
}

set opts [dict create -env dev -dry-run 0 -json "" -host "" -port 3306 -db "" -user "" -default-stack ""]
set stacks {}
for {set i 0} {$i < [llength $argv]} {incr i} {
  set a [lindex $argv $i]
  switch -- $a {
    -dry-run { dict set opts -dry-run 1 }
    -stack {
      set v [lindex $argv [incr i]]
      if {![regexp {^([^=]+)=(.+)$} $v -> alias stack]} { usage "-stack ALIAS=STACK" }
      dict set stacks $alias $stack
    }
    -env - -json - -host - -port - -db - -user - -default-stack {
      if {$i + 1 >= [llength $argv]} { usage "$a needs a value" }
      dict set opts $a [lindex $argv [incr i]]
    }
    -h - -help - --help { usage }
    default { usage "unknown option $a" }
  }
}

proc source_rows {opts} {
  if {[dict get $opts -json] ne ""} {
    package require json
    set f [open [dict get $opts -json]]
    set rows [::json::json2dict [read $f]]
    close $f
    return $rows
  }
  foreach k {-host -db -user} {
    if {[dict get $opts $k] eq ""} { usage "-json FILE or -host, -db and -user" }
  }
  if {![info exists ::env(CODEBUILD_DB_PASSWORD)]} { usage "set CODEBUILD_DB_PASSWORD" }
  package require tdbc::mysql
  tdbc::mysql::connection create src -host [dict get $opts -host] -port [dict get $opts -port] \
    -database [dict get $opts -db] -user [dict get $opts -user] -password $::env(CODEBUILD_DB_PASSWORD)
  try {
    return [src allrows -as dicts {select * from apps order by id}]
  } finally {
    src close
  }
}

set rows [source_rows $opts]
::trails::configs::setenv [dict get $opts -env]
::trails::app::boot -migrate 0 -quiet 1

set import [::trails::di::get ImportService]
lassign [$import plan $rows $stacks [dict get $opts -default-stack]] actions errors

puts "codebuild-app: [llength $rows] apps"
foreach a $actions {
  lassign $a kind id alias values
  set what [expr {$kind eq "update" ? "update $id" : "create"}]
  puts [format "  %-12s %-30s %s" $what $alias \
    [join [lmap {k v} $values { string cat $k=$v }] " "]]
}
if {[llength $errors]} {
  puts stderr "\n[llength $errors] problem(s), nothing imported:"
  foreach e $errors { puts stderr "  - $e" }
  exit 1
}
if {[dict get $opts -dry-run]} {
  puts "\n-dry-run: nothing written"
  exit 0
}
try {
  set ids [$import apply $actions]
} trap {TRAILS VALIDATION} {err} {
  puts stderr "\nnothing imported: $err"
  exit 1
}
puts "\nimported: [llength $ids] apps"
