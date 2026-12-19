#!/usr/bin/env tclsh9.0
# Spike: Docker Engine API over the Unix socket, through tjit's FFI.
#
#   tclsh9.0 spikes/docker_unix.tcl ?SERVICE?
#
# 1. socket(AF_UNIX) + connect (libc) -> fd
# 2. fd -> Tcl channel: Tcl_MakeFileChannel + Tcl_RegisterChannel (libtcl)
# 3. minimal HTTP/1.1 client: GET /version, GET /services, GET /tasks
# 4. log stream (follow) read with chan event, multiplexed frames decoded

package require Tcl 9
package require tjit

namespace eval ::dockerapi {
  variable sock_path /var/run/docker.sock
  variable api v1.47
  variable loaded 0

  proc Load {} {
    variable loaded
    if {$loaded} return
    tjit::ffi::lib dk_libc {libc.so.6 libc.so}
    tjit::ffi::func dk_libc socket {domain:int type:int protocol:int} int
    tjit::ffi::func dk_libc connect {fd:int addr:bytes len:uint32} int
    tjit::ffi::func dk_libc {close c_close} {fd:int} int
    tjit::ffi::lib dk_tcl [list [file tail [info nameofexecutable]] libtcl9.0.so libtcl9.0.so.0 libtcl9.1.so]
    tjit::ffi::func dk_tcl Tcl_MakeFileChannel {handle:intptr mode:int} pointer
    tjit::ffi::func dk_tcl Tcl_RegisterChannel {interp:intptr chan:pointer} void
    tjit::ffi::func dk_tcl Tcl_GetChannelName {chan:pointer} string
    set loaded 1
  }

  # struct sockaddr_un: sa_family_t (uint16, AF_UNIX=1) + char sun_path[108]
  proc SockaddrUn {path} {
    set p [encoding convertto utf-8 $path]
    if {[string length $p] >= 108} { error "socket path too long: $path" }
    return [binary format su1a108 1 $p]
  }

  # A Tcl channel (read/write, non-blocking off) connected to the socket
  proc connect_unix {{path ""}} {
    variable sock_path
    Load
    if {$path eq ""} { set path $sock_path }
    set fd [socket 1 1 0]                 ;# AF_UNIX, SOCK_STREAM
    if {$fd < 0} { error "socket() failed" }
    set addr [SockaddrUn $path]
    if {[connect $fd $addr [string length $addr]] != 0} {
      c_close $fd
      error "connect($path) failed (permission? is dockerd running?)"
    }
    # TCL_READABLE|TCL_WRITABLE = 6
    set chan [Tcl_MakeFileChannel $fd 6]
    Tcl_RegisterChannel [::jtmir::interp] $chan
    set name [Tcl_GetChannelName $chan]
    chan configure $name -translation binary -buffering full
    return $name
  }

  proc WriteRequest {ch method path {body ""} {headers {}}} {
    variable api
    set req "$method /$api$path HTTP/1.1\r\nHost: docker\r\nConnection: close\r\n"
    foreach {k v} $headers { append req "$k: $v\r\n" }
    if {$body ne ""} {
      set body [encoding convertto utf-8 $body]
      append req "Content-Type: application/json\r\nContent-Length: [string length $body]\r\n"
    }
    append req "\r\n"
    puts -nonewline $ch $req
    if {$body ne ""} { puts -nonewline $ch $body }
    flush $ch
  }

  # Status line and headers -> {status headers}
  proc ReadHead {ch} {
    if {[gets $ch line] < 0} { error "connection closed before the response" }
    if {![regexp {^HTTP/1\.[01] (\d{3})} $line -> status]} { error "bad status line: $line" }
    set headers {}
    while {[gets $ch line] >= 0} {
      set line [string trimright $line \r]
      if {$line eq ""} break
      if {[regexp {^([^:]+):\s*(.*)$} $line -> k v]} {
        dict set headers [string tolower $k] $v
      }
    }
    list $status $headers
  }

  proc ReadBody {ch headers} {
    if {[string tolower [dict getdef $headers transfer-encoding ""]] eq "chunked"} {
      set body ""
      while {1} {
        gets $ch sz
        set sz [string trim [lindex [split $sz \;] 0]]
        scan $sz %x n
        if {$n == 0} { gets $ch; break }
        append body [read $ch $n]
        gets $ch
      }
      return $body
    }
    if {[dict exists $headers content-length]} {
      return [read $ch [dict get $headers content-length]]
    }
    read $ch
  }

  # A simple call: -> {status body} (body decoded as UTF-8, lenient)
  proc call {method path {body ""}} {
    set ch [connect_unix]
    try {
      WriteRequest $ch $method $path $body
      lassign [ReadHead $ch] status headers
      set raw [ReadBody $ch $headers]
      return [list $status [encoding convertfrom -profile replace utf-8 $raw]]
    } finally {
      close $ch
    }
  }

  # ---- log stream ---------------------------------------------------------
  # follow: the response is chunked; the payload is a stream of frames
  # [stream:1][0 0 0][size:4 big endian][data:size] (no TTY).
  # cmd is called as: {*}cmd stream line   (stream: stdout|stderr|end)

  proc logs {service cmd {tail 20}} {
    set ch [connect_unix]
    WriteRequest $ch GET "/services/$service/logs?follow=1&stdout=1&stderr=1&timestamps=1&tail=$tail"
    lassign [ReadHead $ch] status headers
    if {$status ne "200"} {
      set err [ReadBody $ch $headers]
      close $ch
      error "logs: HTTP $status $err"
    }
    variable streams
    set streams($ch) [dict create cmd $cmd chunk "" frames "" left 0]
    chan configure $ch -blocking 0
    chan event $ch readable [list ::dockerapi::LogReadable $ch]
    return $ch
  }

  proc logs_close {ch} {
    variable streams
    catch {close $ch}
    unset -nocomplain streams($ch)
  }

  # Non-blocking: de-chunk into "frames", then cut whole frames
  proc LogReadable {ch} {
    variable streams
    set st $streams($ch)
    set data [read $ch]
    dict append st chunk $data
    # de-chunk
    set buf [dict get $st chunk]
    set left [dict get $st left]
    set out ""
    while {1} {
      if {$left > 0} {
        set take [string range $buf 0 $left-1]
        append out $take
        set buf [string range $buf [string length $take] end]
        incr left -[string length $take]
        if {$left > 0} break
        set buf [string range $buf 2 end]   ;# CRLF after the chunk (may be split: tolerated)
        continue
      }
      set i [string first \r\n $buf]
      if {$i < 0} break
      set szline [string range $buf 0 $i-1]
      set buf [string range $buf $i+2 end]
      if {[scan $szline %x left] != 1} { set left 0; continue }
      if {$left == 0} { set buf ""; break }
    }
    dict set st chunk $buf
    dict set st left $left
    dict append st frames $out
    # frames
    set fr [dict get $st frames]
    set cmd [dict get $st cmd]
    while {[string length $fr] >= 8} {
      binary scan $fr cu1x3Iu1 kind size
      if {[string length $fr] < 8 + $size} break
      set payload [string range $fr 8 [expr {7 + $size}]]
      set fr [string range $fr [expr {8 + $size}] end]
      set name [expr {$kind == 2 ? "stderr" : "stdout"}]
      foreach line [split [string trimright [encoding convertfrom -profile replace utf-8 $payload] \n] \n] {
        {*}$cmd $name $line
      }
    }
    dict set st frames $fr
    set streams($ch) $st
    if {[eof $ch]} {
      {*}$cmd end ""
      logs_close $ch
    }
  }
}

# ---------------------------------------------------------------------------
if {[info script] eq $::argv0} {
  package require json   ;# tcllib, only to print the spike results

  set t [clock milliseconds]
  lassign [::dockerapi::call GET /version] st body
  set v [::json::json2dict $body]
  puts "GET /version -> $st: Docker [dict get $v Version], API [dict get $v ApiVersion] ([expr {[clock milliseconds]-$t}] ms)"

  set t [clock milliseconds]
  lassign [::dockerapi::call GET /services] st body
  set services [::json::json2dict $body]
  puts "GET /services -> $st: [llength $services] service(s) ([expr {[clock milliseconds]-$t}] ms)"
  foreach s $services {
    set spec [dict get $s Spec]
    set img [lindex [split [dict get $spec TaskTemplate ContainerSpec Image] @] 0]
    set replicas [expr {[dict exists $spec Mode Replicated] ? [dict get $spec Mode Replicated Replicas] : "global"}]
    set ports {}
    if {[dict exists $s Endpoint Ports]} {
      foreach p [dict get $s Endpoint Ports] {
        lappend ports "[dict getdef $p PublishedPort ?]->[dict get $p TargetPort]/[dict get $p Protocol]"
      }
    }
    puts "  [dict get $s ID] [dict get $spec Name] $img replicas=$replicas ports=[join $ports {, }]"
  }

  set svc [expr {[llength $argv] ? [lindex $argv 0] : [dict get [lindex $services 0] Spec Name]}]
  lassign [::dockerapi::call GET "/tasks?filters=[string map {\" %22 \{ %7B \} %7D : %3A , %2C \[ %5B \] %5D} "{\"service\":\[\"$svc\"\]}"]"] st body
  set tasks [::json::json2dict $body]
  puts "GET /tasks (service $svc) -> $st: [llength $tasks] task(s)"
  foreach tk $tasks {
    puts "  [dict get $tk ID] desired=[dict get $tk DesiredState] state=[dict get $tk Status State] node=[dict get $tk NodeID] err=[dict getdef [dict get $tk Status] Err {}]"
  }

  lassign [::dockerapi::call GET /services/nao-existe] st body
  puts "GET /services/nao-existe -> $st: [string trim $body]"

  puts "logs of $svc (follow, 3 s, event loop):"
  set ::nlines 0
  proc on_line {stream line} {
    if {$stream eq "end"} { puts "  <end of stream>"; return }
    incr ::nlines
    if {$::nlines <= 5} { puts "  \[$stream\] [string range $line 0 140]" }
  }
  set ch [::dockerapi::logs $svc on_line 20]
  after 3000 {set ::done 1}
  vwait ::done
  ::dockerapi::logs_close $ch
  puts "  $::nlines line(s) received; stream closed"
}
