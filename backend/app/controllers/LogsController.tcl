namespace import ::trails::controllers::Controller

namespace eval ::controllers {

  # The logs of the SPA by websocket (/ws), the protocol of the old backend
  # (frontend/.../api/WebSocketClient.scala): messages {msgType, msg}.
  #
  #   -> {msgType: logStart, msg: {serviceName, tail}}   docker service logs -f
  #   -> {msgType: logStop}
  #   -> {msgType: awsLogsStreamStart, msg: {id}}         CloudWatch of a build
  #   -> {msgType: awsLogsStreamStop}
  #   <- {msgType: log|info|error|stopped, msg: text}
  #
  # Only admins with a session (the cookie trails_session goes with the
  # upgrade); origin_check refuses upgrades of other sites. One stream for
  # each connection: a start stops the previous.
  oo::class create LogsController {
    Controller {
      route-path /ws
      websocket true
      roles {websocket admin}
      inject {AppBuildService}
    }

    # sock -> {kind docker ch CHAN} | {kind aws after ID ...}
    variable Streams

    method Msg {sock type text} {
      my send $sock [::sjson::encode dict [dict create msgType $type msg $text] \
        -tpl {msgType str msg str} -indent false]
    }

    method on_open {sock info} {
      if {![info exists Streams]} { set Streams [dict create] }
    }

    method on_close {sock} {
      my Stop $sock
    }

    method on_message {sock text} {
      if {[catch {::sjson::json2dict $text} d] || [llength $d] % 2 || ![dict exists $d msgType]} {
        my Msg $sock error "invalid message format. use {msgType, msg}"
        return
      }
      set msg [dict getdef $d msg {}]
      if {[llength $msg] % 2} { set msg {} }
      switch -- [dict get $d msgType] {
        logStart { my DockerStart $sock [dict getdef $msg serviceName ""] [dict getdef $msg tail 100] }
        logStop - awsLogsStreamStop {
          my Stop $sock
          my Msg $sock info "log stopped"
        }
        awsLogsStreamStart { my AwsStart $sock [dict getdef $msg id ""] }
        default { my Msg $sock error "unknown msgType [dict get $d msgType]" }
      }
    }

    method Stop {sock} {
      if {![info exists Streams] || ![dict exists $Streams $sock]} return
      set st [dict get $Streams $sock]
      dict unset Streams $sock
      switch -- [dict get $st kind] {
        docker { ::docker::logs_close [dict get $st ch] }
        aws { after cancel [dict get $st after] }
      }
    }

    # ---- docker service logs --follow

    method DockerStart {sock service tail} {
      my Stop $sock
      if {$service eq ""} {
        my Msg $sock error "serviceName is required"
        return
      }
      if {![string is integer -strict $tail] || $tail < 0 || $tail > 10000} { set tail 100 }
      set self [info object namespace [self]]::my
      try {
        set ch [::docker::logs_follow $service [list $self DockerLine $sock] $tail]
      } trap {DOCKER} {err} {
        my Msg $sock error "docker: $err"
        return
      }
      dict set Streams $sock [dict create kind docker ch $ch]
      my Msg $sock info "log to $service started"
    }

    method DockerLine {sock stream line} {
      if {$stream eq "end"} {
        if {[dict exists $Streams $sock]} { dict unset Streams $sock }
        my Msg $sock stopped "end of file"
        return
      }
      # a client that has gone: an error stops the stream (logs_follow)
      if {![my Msg $sock log $line]} { error closed }
    }

    # ---- CloudWatch Logs of a build (GetLogEvents, every 2 s until the build
    # ends and no new event comes)

    method AwsStart {sock id} {
      my Stop $sock
      if {![string is integer -strict $id]} {
        my Msg $sock error "id is required"
        return
      }
      try {
        set b [$appBuildService get $id]
        if {$b eq ""} {
          my Msg $sock error "build $id not found"
          return
        }
        if {[$b prop logs_stream_name] eq "" && [$b prop current_phase] ne "COMPLETED"} {
          # the logs appear some seconds after StartBuild
          $b destroy
          set b [$appBuildService refresh $id]
        }
        set app [::domain::App find {id = :id} [dict create id [$b prop app_id]]]
        set st [dict create kind aws id $id group [$b prop logs_group_name] stream [$b prop logs_stream_name] \
          region [expr {$app eq "" ? [::aws::region] : [$app prop aws_region]}] token "" after "" idle 0]
        if {$app ne ""} { $app destroy }
        $b destroy
      } trap {AWS} {err} {
        my Msg $sock error "aws: $err"
        return
      }
      dict set Streams $sock $st
      my Msg $sock info "aws logs to $id started"
      my AwsPoll $sock
    }

    method AwsPoll {sock} {
      if {![dict exists $Streams $sock]} return
      set st [dict get $Streams $sock]
      set self [info object namespace [self]]::my
      try {
        if {[dict get $st stream] eq ""} {
          # not yet: the state of the build, and wait
          set b [$appBuildService refresh [dict get $st id]]
          set done [expr {$b eq "" || [$b prop current_phase] eq "COMPLETED"}]
          if {$b ne ""} {
            dict set st group [$b prop logs_group_name]
            dict set st stream [$b prop logs_stream_name]
            $b destroy
          }
          if {$done && [dict get $st stream] eq ""} {
            dict unset Streams $sock
            my Msg $sock stopped "no logs"
            return
          }
        } else {
          set body [dict create logGroupName [dict get $st group] logStreamName [dict get $st stream] startFromHead 1]
          set tpl {logGroupName str logStreamName str startFromHead bool nextToken str}
          if {[dict get $st token] ne ""} { dict set body nextToken [dict get $st token] }
          set r [::aws::json_call logs Logs_20140328.GetLogEvents [dict get $st region] \
            [::sjson::encode dict $body -tpl $tpl -indent false]]
          set events [dict getdef $r events {}]
          foreach e $events {
            foreach line [split [string trimright [dict getdef $e message ""] \n] \n] {
              if {![my Msg $sock log $line]} { my Stop $sock; return }
            }
          }
          set next [dict getdef $r nextForwardToken ""]
          set same [expr {$next eq [dict get $st token]}]
          dict set st token $next
          if {$same || ![llength $events]} {
            # nothing new: has the build ended?
            dict incr st idle
            set b [$appBuildService refresh [dict get $st id]]
            set phase [expr {$b eq "" ? "COMPLETED" : [$b prop current_phase]}]
            if {$b ne ""} { $b destroy }
            if {$phase eq "COMPLETED" && [dict get $st idle] >= 2} {
              dict unset Streams $sock
              my Msg $sock stopped "end of logs"
              return
            }
          } else {
            dict set st idle 0
            # more pages now
            dict set st after [after 0 [list $self AwsPoll $sock]]
            dict set Streams $sock $st
            return
          }
        }
      } trap {AWS} {err} {
        dict unset Streams $sock
        my Msg $sock error "aws: $err"
        return
      }
      dict set st after [after 2000 [list $self AwsPoll $sock]]
      dict set Streams $sock $st
    }
  }
}
