# Docker Engine API over the Unix socket (swarm.docker.socket), through the
# FFI of tjit: socket + connect of libc, and the fd as a Tcl channel
# (Tcl_MakeFileChannel). Validated in spikes/docker_unix.tcl.
#
#   ::docker::call GET /services            -> {status body}
#   ::docker::json GET /services            -> the body parsed (dict/list),
#                                              error DOCKER <status> otherwise
#   ::docker::logs_follow service cmd ?tail? -> a channel (chan event);
#                                              {*}cmd stdout|stderr|end line

package require tjit

namespace eval ::docker {
  variable loaded 0
  variable streams

  proc socket_path {} { ::swarm::cfg_or docker socket /var/run/docker.sock }
  proc api_version {} { ::swarm::cfg_or docker api_version v1.47 }

  proc Load {} {
    variable loaded
    if {$loaded} return
    tjit::ffi::lib dk_libc {libc.so.6 libc.so}
    tjit::ffi::func dk_libc {socket dk_socket} {domain:int type:int protocol:int} int
    tjit::ffi::func dk_libc {connect dk_connect} {fd:int addr:bytes len:uint32} int
    tjit::ffi::func dk_libc {close dk_close} {fd:int} int
    tjit::ffi::lib dk_tcl [list [file tail [info nameofexecutable]] libtcl9.0.so libtcl9.0.so.0 libtcl9.1.so]
    tjit::ffi::func dk_tcl Tcl_MakeFileChannel {handle:intptr mode:int} pointer
    tjit::ffi::func dk_tcl Tcl_RegisterChannel {interp:intptr chan:pointer} void
    tjit::ffi::func dk_tcl Tcl_GetChannelName {chan:pointer} string
    set loaded 1
  }

  # A channel connected to the socket of dockerd
  proc connect {} {
    Load
    set path [socket_path]
    set p [encoding convertto utf-8 $path]
    if {[string length $p] >= 108} { Error 0 "socket path too long: $path" }
    # struct sockaddr_un: sa_family_t AF_UNIX (1) + char sun_path[108]
    set addr [binary format su1a108 1 $p]
    set fd [dk_socket 1 1 0]
    if {$fd < 0} { Error 0 "socket() failed" }
    if {[dk_connect $fd $addr [string length $addr]] != 0} {
      dk_close $fd
      Error 0 "cannot connect to $path (is dockerd running? permission of the socket?)"
    }
    # TCL_READABLE|TCL_WRITABLE
    set chan [Tcl_MakeFileChannel $fd 6]
    Tcl_RegisterChannel [::jtmir::interp] $chan
    set name [Tcl_GetChannelName $chan]
    chan configure $name -translation binary -buffering full
    return $name
  }

  proc Error {status message} {
    return -code error -level 2 -errorcode [list DOCKER $status] $message
  }

  # %-encoding of a query value
  proc enc {s} {
    set out ""
    foreach b [split [encoding convertto utf-8 $s] ""] {
      if {[regexp {^[A-Za-z0-9._~-]$} $b]} {
        append out $b
      } else {
        append out [format %%%02X [scan $b %c]]
      }
    }
    return $out
  }

  # ?filters=... of the API: dict {name {values}}
  proc filters {d} {
    set parts {}
    dict for {k vs} $d {
      lappend parts "\"$k\":\[[join [lmap v $vs { string cat \" $v \" }] ,]\]"
    }
    enc "\{[join $parts ,]\}"
  }

  proc WriteRequest {ch method path body headers} {
    set req "$method /[api_version]$path HTTP/1.1\r\nHost: docker\r\nConnection: close\r\n"
    foreach {k v} $headers { append req "$k: $v\r\n" }
    if {$body ne "" || $method in {POST PUT}} {
      set body [encoding convertto utf-8 $body]
      append req "Content-Type: application/json\r\nContent-Length: [string length $body]\r\n"
    }
    append req "\r\n"
    puts -nonewline $ch $req
    if {$body ne ""} { puts -nonewline $ch $body }
    flush $ch
  }

  proc ReadHead {ch} {
    if {[gets $ch line] < 0} { Error 0 "dockerd closed the connection" }
    if {![regexp {^HTTP/1\.[01] (\d{3})} $line -> status]} { Error 0 "bad status line: $line" }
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
      while {[gets $ch sz] >= 0} {
        if {[scan [string trim [lindex [split $sz \;] 0]] %x n] != 1 || $n == 0} break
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

  # -> {status body-bytes}
  proc raw {method path {body ""} {headers {}}} {
    set ch [connect]
    try {
      WriteRequest $ch $method $path $body $headers
      lassign [ReadHead $ch] status h
      list $status [ReadBody $ch $h]
    } finally {
      close $ch
    }
  }

  # -> {status body-text}
  proc call {method path {body ""} {headers {}}} {
    lassign [raw $method $path $body $headers] status bytes
    list $status [encoding convertfrom -profile replace utf-8 $bytes]
  }

  # The body parsed; 2xx only, else error DOCKER <status> with the message
  # of dockerd
  proc json {method path {body ""} {headers {}}} {
    lassign [call $method $path $body $headers] status text
    if {$status < 200 || $status > 299} {
      set msg [string trim $text]
      catch { set msg [dict get [::sjson::json2dict $text] message] }
      Error $status $msg
    }
    if {[string trim $text] eq ""} { return "" }
    ::sjson::json2dict $text
  }

  # The text of the value of a key of the top object of a JSON text (for
  # Spec: sent back as it came, with its types)
  proc json_member {text key} {
    set n [string length $text]
    set depth 0
    set i 0
    while {$i < $n} {
      set c [string index $text $i]
      if {$c eq "\""} {
        set j [StringEnd $text $i]
        if {$depth == 1 && [string range $text $i+1 $j-1] eq $key} {
          set k [string first : $text $j]
          set start [expr {$k + 1}]
          while {[string is space [string index $text $start]]} { incr start }
          return [string range $text $start [ValueEnd $text $start]]
        }
        set i [expr {$j + 1}]
        continue
      }
      if {$c eq "\{" || $c eq "\["} { incr depth } elseif {$c eq "\}" || $c eq "\]"} { incr depth -1 }
      incr i
    }
    return ""
  }

  proc StringEnd {text i} {
    set n [string length $text]
    for {set j [expr {$i + 1}]} {$j < $n} {incr j} {
      set c [string index $text $j]
      if {$c eq "\\"} { incr j; continue }
      if {$c eq "\""} { return $j }
    }
    return $n
  }

  # Index of the last character of the value that starts at i
  proc ValueEnd {text i} {
    set c [string index $text $i]
    if {$c eq "\""} { return [StringEnd $text $i] }
    if {$c ne "\{" && $c ne "\["} {
      regexp -start $i -indices {[^,\}\]\s]*} $text r
      return [lindex $r 1]
    }
    set depth 0
    set n [string length $text]
    for {set j $i} {$j < $n} {incr j} {
      set c [string index $text $j]
      if {$c eq "\""} { set j [StringEnd $text $j]; continue }
      if {$c eq "\{" || $c eq "\["} { incr depth } elseif {$c eq "\}" || $c eq "\]"} {
        incr depth -1
        if {$depth == 0} { return $j }
      }
    }
    return [expr {$n - 1}]
  }

  # ---- logs: frames [stream:1][0 0 0][size:4 BE][data] (services without TTY)

  # {stream line} pairs of the frames in bytes; returns {pairs rest}
  proc Frames {bytes} {
    set out {}
    while {[string length $bytes] >= 8} {
      binary scan $bytes cu1x3Iu1 kind size
      if {[string length $bytes] < 8 + $size} break
      set payload [string range $bytes 8 [expr {7 + $size}]]
      set bytes [string range $bytes [expr {8 + $size}] end]
      set name [expr {$kind == 2 ? "stderr" : "stdout"}]
      foreach line [split [string trimright [encoding convertfrom -profile replace utf-8 $payload] \n] \n] {
        lappend out $name $line
      }
    }
    list $out $bytes
  }

  # The logs of a service or task until now: {stream line ...}
  proc logs {kind id {tail all}} {
    lassign [raw GET "/$kind/[enc $id]/logs?stdout=1&stderr=1&timestamps=1&tail=$tail"] status bytes
    if {$status != 200} {
      set msg [encoding convertfrom -profile replace utf-8 $bytes]
      catch { set msg [dict get [::sjson::json2dict $msg] message] }
      Error $status $msg
    }
    lindex [Frames $bytes] 0
  }

  # Follow the logs of a service (event loop): {*}cmd stream line, and
  # {*}cmd end "" at the end. Returns the channel, for logs_close
  proc logs_follow {service cmd {tail 100}} {
    variable streams
    set ch [connect]
    WriteRequest $ch GET "/services/[enc $service]/logs?follow=1&stdout=1&stderr=1&timestamps=1&tail=$tail" "" {}
    lassign [ReadHead $ch] status headers
    if {$status ne "200"} {
      set err [encoding convertfrom -profile replace utf-8 [ReadBody $ch $headers]]
      close $ch
      catch { set err [dict get [::sjson::json2dict $err] message] }
      Error $status $err
    }
    set chunked [expr {[string tolower [dict getdef $headers transfer-encoding ""]] eq "chunked"}]
    set streams($ch) [dict create cmd $cmd buf "" left 0 frames "" chunked $chunked]
    chan configure $ch -blocking 0
    chan event $ch readable [list ::docker::LogReadable $ch]
    return $ch
  }

  proc logs_close {ch} {
    variable streams
    catch {close $ch}
    unset -nocomplain streams($ch)
  }

  proc LogReadable {ch} {
    variable streams
    if {![info exists streams($ch)]} return
    set st $streams($ch)
    set data [read $ch]
    if {[dict get $st chunked]} {
      lassign [Dechunk [dict get $st buf]$data [dict get $st left]] out buf left
      dict set st buf $buf
      dict set st left $left
    } else {
      set out $data
    }
    lassign [Frames [dict get $st frames]$out] pairs rest
    dict set st frames $rest
    set streams($ch) $st
    set cmd [dict get $st cmd]
    foreach {name line} $pairs {
      if {[catch {{*}$cmd $name $line}]} { logs_close $ch; return }
    }
    if {[eof $ch]} {
      logs_close $ch
      catch {{*}$cmd end ""}
    }
  }

  # Remove the chunked encoding of what has arrived: {data rest left}
  proc Dechunk {buf left} {
    set out ""
    while {1} {
      if {$left > 0} {
        set take [string range $buf 0 $left-1]
        append out $take
        set buf [string range $buf [string length $take] end]
        incr left -[string length $take]
        if {$left > 0} break
        set left -2
      }
      if {$left < 0} {
        # the CRLF after a chunk
        if {[string length $buf] < 2} break
        set buf [string range $buf 2 end]
        set left 0
      }
      set i [string first \r\n $buf]
      if {$i < 0} break
      set szline [string range $buf 0 $i-1]
      set buf [string range $buf $i+2 end]
      if {[scan $szline %x left] != 1} { set left 0; continue }
      if {$left == 0} { set buf ""; break }
    }
    list $out $buf $left
  }
}
