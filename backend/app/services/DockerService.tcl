namespace import ::trails::services::Service

namespace eval ::services {
    # The swarm, by the Engine API (::docker), in the shapes the SPA reads
    # (Service and CmdResult of models.scala). docker stack deploy and docker
    # login stay with the CLI: the compose and the registry auth are of it.
    oo::class create DockerService {
    Service {}

    method domain {} { return ::domain::Stack }

    # ---- formats of the CLI

    # repository/name:tag@sha256:... -> name:tag
    method image {ref} {
      set ref [lindex [split $ref @] 0]
      lindex [split $ref /] end
    }

    method ports {endpoint} {
      set out {}
      foreach p [dict getdef $endpoint Ports {}] {
        set pub [dict getdef $p PublishedPort ""]
        set t "[dict get $p TargetPort]/[dict getdef $p Protocol tcp]"
        lappend out [expr {$pub eq "" ? $t : "*:$pub->$t"}]
      }
      join $out ", "
    }

    # 2026-12-18T17:45:30.123Z -> seconds
    method seconds {ts} {
      if {[catch {clock scan [string range $ts 0 18] -format "%Y-%m-%dT%H:%M:%S" -timezone :UTC} t]} {
        return ""
      }
      return $t
    }

    # "about an hour ago", as the CLI shows the state of a task
    method ago {ts} {
      set t [my seconds $ts]
      if {$t eq ""} { return "" }
      set d [expr {max(0, [clock seconds] - $t)}]
      foreach {unit secs} {year 31536000 month 2592000 week 604800 day 86400 hour 3600 minute 60 second 1} {
        if {$d >= $secs} {
          set n [expr {$d / $secs}]
          return "$n $unit[expr {$n > 1 ? "s" : ""}] ago"
        }
      }
      return "now"
    }

    # ---- services

    # [{id name image replicas ports node err desiredState currentState}], by
    # name. The last four are of the tasks of the service (see summary)
    method services {} {
      set services [::docker::json GET /services?status=true]
      if {![llength $services]} { return {} }
      set nodes [my nodes]
      set tasks [dict create]
      foreach t [::docker::json GET /tasks] {
        dict lappend tasks [dict getdef $t ServiceID ""] $t
      }
      set out {}
      foreach s $services {
        set id [dict get $s ID]
        set spec [dict get $s Spec]
        set name [dict get $spec Name]
        set st [dict getdef $s ServiceStatus {}]
        set replicas "[dict getdef $st RunningTasks 0]/[dict getdef $st DesiredTasks 0]"
        if {[dict exists $spec Mode Global]} { append replicas " (global)" }
        lappend out [dict create \
          id $id \
          name $name \
          image [my image [dict getdef $spec TaskTemplate ContainerSpec Image ""]] \
          replicas $replicas \
          ports [my ports [dict getdef $s Endpoint {}]] \
          {*}[my summary [my task_rows $name [dict getdef $tasks $id {}] $nodes]]]
      }
      lsort -command [list apply {{a b} { string compare [dict get $a name] [dict get $b name] }}] $out
    }

    # {node err desiredState currentState} of a service, from its task_rows:
    # the nodes of the current tasks, and the state of the first of them that
    # is not running (else of the first). The error of a task that is
    # restarting is in the previous one of the same slot
    method summary {rows} {
      if {![llength $rows]} {
        return [dict create node - err "" desiredState - currentState -]
      }
      set current [lmap r $rows {
        if {[dict get $r desiredState] in {Shutdown Remove}} continue
        set r
      }]
      if {![llength $current]} { set current [lrange $rows 0 0] }
      set task [lindex $current 0]
      foreach r $current {
        if {![string match Running* [dict get $r currentState]]} { set task $r; break }
      }
      set err [dict get $task err]
      if {$err eq "" && ![string match Running* [dict get $task currentState]]} {
        foreach r $rows {
          if {[dict get $r name] eq [dict get $task name] && [dict get $r err] ne ""} {
            set err [dict get $r err]
            break
          }
        }
      }
      set names [lsort -unique [lmap r $current {
        if {[dict get $r node] eq ""} continue
        dict get $r node
      }]]
      dict create \
        node [expr {[llength $names] ? [join $names ", "] : "-"}] \
        err $err \
        desiredState [dict get $task desiredState] \
        currentState [dict get $task currentState]
    }

    # id -> hostname
    method nodes {} {
      set nodes [dict create]
      foreach n [::docker::json GET /nodes] {
        dict set nodes [dict get $n ID] [dict getdef $n Description Hostname [dict get $n ID]]
      }
      return $nodes
    }

    # The tasks of a service (id or name), as docker service ps:
    # [{id name image node desiredState currentState err ports}]
    method tasks {service} {
      set svc [::docker::json GET /services/[::docker::enc $service]]
      set tasks [::docker::json GET /tasks?filters=[::docker::filters [dict create service [list [dict get $svc ID]]]]]
      my task_rows [dict get $svc Spec Name] $tasks [my nodes]
    }

    # The tasks of the API (of the service name) in the shape of tasks
    method task_rows {name tasks nodes} {
      set rows {}
      foreach t $tasks {
        set slot [dict getdef $t Slot ""]
        set node [dict getdef $t NodeID ""]
        set status [dict getdef $t Status {}]
        set state [dict getdef $status State ""]
        set secs [my seconds [dict getdef $status Timestamp ""]]
        lappend rows [list [expr {$slot eq "" ? 0 : $slot}] [expr {$secs eq "" ? 0 : $secs}] [dict create \
          id [dict get $t ID] \
          name "$name.[expr {$slot eq "" ? $node : $slot}]" \
          image [my image [dict getdef $t Spec ContainerSpec Image ""]] \
          node [dict getdef $nodes $node $node] \
          desiredState [string totitle [dict getdef $t DesiredState ""]] \
          currentState [string trim "[string totitle $state] [my ago [dict getdef $status Timestamp ""]]"] \
          err [dict getdef $status Err ""] \
          ports [my ports [dict create Ports [dict getdef $status PortStatus Ports {}]]]]]
      }
      # by slot, the newest first (as the CLI; lsort is stable)
      set rows [lsort -integer -decreasing -index 1 $rows]
      lmap r [lsort -integer -index 0 $rows] { lindex $r 2 }
    }

    # CmdResult {error messages}
    method ok {args} { dict create error 0 messages $args }

    method service_rm {service} {
      ::docker::json DELETE /services/[::docker::enc $service]
      my ok $service
    }

    # docker service update --force: the same spec with
    # TaskTemplate.ForceUpdate + 1 (the spec goes back as it came: with
    # its types, which a dict would lose)
    method service_update {service} {
      lassign [::docker::call GET /services/[::docker::enc $service]] status text
      if {$status != 200} {
        set msg [string trim $text]
        catch { set msg [dict get [::sjson::json2dict $text] message] }
        return -code error -errorcode [list DOCKER $status] $msg
      }
      set d [::sjson::json2dict $text]
      set id [dict get $d ID]
      set version [dict get $d Version Index]
      set spec [::docker::json_member $text Spec]
      set force [dict getdef $d Spec TaskTemplate ForceUpdate 0]
      if {[regexp {"ForceUpdate"\s*:\s*\d+} $spec]} {
        regsub {"ForceUpdate"\s*:\s*\d+} $spec "\"ForceUpdate\":[expr {$force + 1}]" spec
      } elseif {![regsub {"TaskTemplate"\s*:\s*\{\s*\}} $spec "\"TaskTemplate\":\{\"ForceUpdate\":[expr {$force + 1}]\}" spec]} {
        regsub {"TaskTemplate"\s*:\s*\{} $spec "\"TaskTemplate\":\{\"ForceUpdate\":[expr {$force + 1}]," spec
      }
      set r [::docker::json POST "/services/$id/update?version=$version" $spec]
      set msgs [list [dict get $d Spec Name]]
      foreach w [dict getdef $r Warnings {}] { lappend msgs "warning: $w" }
      my ok {*}$msgs
    }

    # The logs of the running tasks of a service in a file of
    # swarm.docker.logs_dir: CmdResult with link:local:/download/logs/FILE
    method service_logs_file {service} {
      set dir [::swarm::cfg_or docker logs_dir ./var/logs]
      file mkdir $dir
      set safe [regsub -all {[^A-Za-z0-9_.-]} $service _]
      set file docker_service_${safe}_[clock format [clock seconds] -format %Y%m%d%H%M%S].log
      set f [open [file join $dir $file] w]
      fconfigure $f -encoding utf-8
      try {
        set n 0
        foreach t [my tasks $service] {
          if {![string match Running* [dict get $t currentState]]} continue
          foreach {stream line} [::docker::logs tasks [dict get $t id]] {
            puts $f "[dict get $t name] $line"
            incr n
          }
        }
      } finally {
        close $f
      }
      my ok "$n lines" "link:local:/download/logs/$file"
    }

    # ---- stacks

    # The compose of the stack with the versions of its apps (stack_var_name
    # -> version_tag), as the old backend
    method compose {stack} {
      set content [$stack prop content]
      set apps [::domain::App find_all {stack_id = :s} [dict create s [$stack prop id]] -orderby {id}]
      set map {}
      foreach a $apps {
        set var [$a prop stack_var_name]
        if {$var ne "" && $var ne "none"} { lappend map $var [$a prop version_tag] }
        $a destroy
      }
      string map $map $content
    }

    # The name goes to an exec and to the filters of the API: rows saved
    # before the format of Stack are refused here too
    method stack_by_name {name} {
      if {![regexp {^[A-Za-z0-9][A-Za-z0-9_.-]*$} $name]} {
        set msg "invalid stack name \"$name\": letters, digits, _ . and -"
        return -code error -errorcode [list SWARM CMD [list $msg]] $msg
      }
      set s [::domain::Stack find {name = :n} [dict create n $name]]
      if {$s eq ""} {
        return -code error -errorcode {SWARM NOT_FOUND} "stack $name not found"
      }
      return $s
    }

    # docker stack deploy --with-registry-auth -c FILE NAME (the CLI), after
    # the login in the ECR of the account (when there is one)
    method stack_deploy {name} {
      set s [my stack_by_name $name]
      try {
        set name [$s prop name]
        set content [my compose $s]
      } finally {
        $s destroy
      }
      set dir [::swarm::cfg_or docker stacks_dir ./var/stacks]
      file mkdir $dir
      set path [file join $dir [regsub -all {[^A-Za-z0-9_.-]} $name _].yml]
      set f [open $path w]
      fconfigure $f -encoding utf-8
      puts $f $content
      close $f
      set msgs {}
      if {[::swarm::cfg_or aws account_id ""] ne ""} {
        lappend msgs {*}[my ecr_login]
      }
      lappend msgs {*}[my Exec docker stack deploy --with-registry-auth --prune=false -c $path $name]
      my ok {*}$msgs
    }

    # docker stack rm by the API: the services, networks, secrets and
    # configs with the label com.docker.stack.namespace
    method stack_rm {name} {
      set s [my stack_by_name $name]
      set name [$s prop name]
      $s destroy
      set f [::docker::filters [dict create label [list com.docker.stack.namespace=$name]]]
      set msgs {}
      foreach {kind path} {service services secret secrets config configs network networks} {
        foreach o [::docker::json GET /$path?filters=$f] {
          set id [dict get $o ID]
          set oname [expr {[dict exists $o Spec Name] ? [dict get $o Spec Name] : [dict getdef $o Name $id]}]
          if {[catch {::docker::json DELETE /$path/$id} err]} {
            lappend msgs "error removing $kind $oname: $err"
          } else {
            lappend msgs "Removing $kind $oname"
          }
        }
      }
      if {![llength $msgs]} { lappend msgs "Nothing found in stack: $name" }
      my ok {*}$msgs
    }

    # docker login in the ECR, with the token of GetAuthorizationToken
    method ecr_login {} {
      set region [::swarm::cfg_or aws region us-east-1]
      set account [::swarm::cfg aws account_id]
      set r [::aws::json_call ecr AmazonEC2ContainerRegistry_V20150921.GetAuthorizationToken $region {{}}]
      set data [lindex [dict get $r authorizationData] 0]
      lassign [split [binary decode base64 [dict get $data authorizationToken]] :] user pass
      set endpoint [dict getdef $data proxyEndpoint "https://$account.dkr.ecr.$region.amazonaws.com"]
      my Exec -input $pass docker login --username $user --password-stdin $endpoint
    }

    # A command, its output as lines; error SWARM CMD with them
    method Exec {args} {
      set input ""
      if {[lindex $args 0] eq "-input"} {
        set input [lindex $args 1]
        set args [lrange $args 2 end]
      }
      set cmd [list exec -ignorestderr {*}$args 2>@1]
      if {$input ne ""} { set cmd [linsert $cmd end-1 << $input] }
      if {[catch $cmd out opts]} {
        set lines [lsearch -all -inline -not -exact [split $out \n] {}]
        return -code error -errorcode [list SWARM CMD $lines] [join $lines \n]
      }
      lsearch -all -inline -not -exact [split $out \n] {}
    }
  }
}
