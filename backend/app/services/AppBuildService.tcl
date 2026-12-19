namespace import ::trails::services::Service

namespace eval ::services {

  # The builds of the apps in AWS CodeBuild (::aws). The version of the
  # build is the next of the app (::swarm::version_step); the app takes it
  # only when the build SUCCEEDED (the old backend took it on any end, and
  # a deploy would ask for an image that was never pushed).
  oo::class create AppBuildService {
    Service {}

    # The last builds of an app (the SPA shows 10)
    method of_app {app_id {limit 10}} {
      my list {app_id = :a} [dict create a $app_id] -orderby {id desc} -limit $limit
    }

    # The builds not finished of an app
    method running_of_app {app_id} {
      my list {app_id = :a and current_phase <> :c} [dict create a $app_id c COMPLETED]
    }

    method running {} {
      my list {current_phase <> :c} [dict create c COMPLETED] -orderby {id}
    }

    method last_of_app {app_id} {
      lindex [my of_app $app_id 1] 0
    }

    # ---- CodeBuild

    method codebuild {target body {region ""}} {
      if {$region eq ""} { set region [::aws::region] }
      ::aws::json_call codebuild CodeBuild_20161006.$target $region $body
    }

    # 2026-12-18T17:45:30.123-03:00 (or a number of seconds, as some SDKs
    # answer) -> local datetime of the columns
    method datetime {v} {
      if {$v eq "" || $v eq "null"} { return "" }
      if {[string is double -strict $v]} {
        set t [expr {int($v)}]
      } elseif {[regexp {^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.\d+)?(Z|[+-]\d\d:?\d\d)?$} $v -> base zone]} {
        set zone [string map {: ""} $zone]
        if {$zone in {"" Z}} { set zone +0000 }
        set t [clock scan "$base$zone" -format "%Y-%m-%dT%H:%M:%S%z"]
      } else {
        return ""
      }
      clock format $t -format "%Y-%m-%d %H:%M:%S"
    }

    # The columns of a build of BatchGetBuilds
    method info_of {b} {
      dict create \
        logs_group_name [dict getdef $b logs groupName ""] \
        logs_stream_name [dict getdef $b logs streamName ""] \
        logs_deep_link [dict getdef $b logs deepLink ""] \
        start_time [my datetime [dict getdef $b startTime ""]] \
        end_time [my datetime [dict getdef $b endTime ""]] \
        current_phase [dict getdef $b currentPhase SUBMITTED] \
        build_status [dict getdef $b buildStatus IN_PROGRESS]
    }

    # environmentVariablesOverride: the variables of the buildspecs (as
    # /env/:app_name) with the version of the build, and build_vars of the
    # app (NAME=value, separated by commas, semicolons or lines)
    method env_of {app version} {
      set vars [dict create \
        IMAGE_TAG $version \
        IMAGE_REPO_NAME [$app prop aws_ecr_repository_name] \
        AWS_DEFAULT_REGION [$app prop aws_region] \
        AWS_ACCOUNT_ID [$app prop aws_account_id] \
        CODE_BASE [$app prop code_base]]
      foreach item [split [$app prop build_vars] ",;\n"] {
        if {[regexp {^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*?)\s*$} $item -> k v]} {
          dict set vars $k $v
        }
      }
      set out {}
      dict for {k v} $vars {
        lappend out [::sjson::encode dict [dict create name $k value $v type PLAINTEXT] \
          -tpl {name str value str type str} -indent false]
      }
      return "\[[join $out ,]\]"
    }

    # StartBuild of the project of the app: the new build (an entity)
    method start {app_id} {
      set apps [::trails::di::get AppService]
      set app [$apps get $app_id]
      if {$app eq ""} {
        return -code error -errorcode {SWARM NOT_FOUND} "app $app_id not found"
      }
      try {
        # a build not finished in CodeBuild (the flag building alone is not
        # trusted: data of the old backend can have it stuck)
        set run [my running_of_app $app_id]
        set busy [llength $run]
        foreach b $run { $b destroy }
        if {$busy} {
          ::trails::services::invalid {building "the app is already building"}
        }
        set version [::swarm::version_step [$app prop version_tag] 1]
        set body "\{\"projectName\":[::sjson::encode value [$app prop aws_project_name] -type str],\"environmentVariablesOverride\":[my env_of $app $version]\}"
        set r [my codebuild StartBuild $body [$app prop aws_region]]
        set b [dict get $r build]
        set now [::swarm::now]
        set build [::domain::AppBuild new {*}[my info_of $b] app_id $app_id build_id [dict get $b id] \
          app_version_tag $version created_at $now updated_at $now]
        my save_build $build
        $app prop building 1
        $app prop updated_at $now
        $app save
      } finally {
        $app destroy
      }
      return $build
    }

    # Insert with NULL in the empty optional columns
    method save_build {build} {
      set values [::swarm::drop_empty [$build to_dict] start_time end_time logs_group_name logs_stream_name logs_deep_link]
      set fresh [::domain::AppBuild new {*}$values]
      try {
        $fresh save
        $build prop id [$fresh prop id]
      } finally {
        $fresh destroy
      }
      return $build
    }

    # The state of CodeBuild in the build; at the end, the app leaves
    # building (and takes the version when it SUCCEEDED). The build, or ""
    method refresh {id} {
      set build [my get $id]
      if {$build eq ""} { return "" }
      try {
        set app [::domain::App find {id = :id} [dict create id [$build prop app_id]]]
        set region [expr {$app eq "" ? "" : [$app prop aws_region]}]
        set b [my fetch_in [$build prop build_id] $region]
        dict for {k v} [my info_of $b] { $build prop $k $v }
        $build prop updated_at [::swarm::now]
        my Update $build
        if {$app ne "" && [$build prop current_phase] eq "COMPLETED" && [$app prop building]} {
          $app prop building 0
          if {[$build prop build_status] eq "SUCCEEDED"} {
            $app prop version_tag [$build prop app_version_tag]
            $app prop last_build_at [::swarm::now]
          }
          $app prop updated_at [::swarm::now]
          $app save
        }
      } on error {err opts} {
        $build destroy
        return -options $opts $err
      } finally {
        if {[info exists app] && $app ne ""} { $app destroy }
      }
      return $build
    }

    method fetch_in {build_id region} {
      set r [my codebuild BatchGetBuilds [::sjson::encode dict [dict create ids [list $build_id]] -tpl {ids {list str}} -indent false] $region]
      set b [lindex [dict getdef $r builds {}] 0]
      if {$b eq ""} {
        return -code error -errorcode {SWARM NOT_FOUND} "build $build_id not in CodeBuild"
      }
      return $b
    }

    # update with NULL in the empty optional columns (datetime)
    method Update {build} {
      set values [$build to_dict]
      set sets {}
      set params [dict create id [dict get $values id]]
      foreach {field col} {logs_group_name logs_group_name logs_stream_name logs_strem_name
                           logs_deep_link logs_deep_link start_time start_time end_time end_time
                           current_phase current_phase build_status build_status updated_at updated_at} {
        lappend sets "$col = :$field"
        set v [dict get $values $field]
        if {$v ne ""} { dict set params $field $v }
      }
      $::tcldb::ds exec "update aws_codebuild_app_builds set [join $sets {, }] where id = :id" $params
    }

    # StopBuild, then the state. The build, or ""
    method stop {id} {
      set build [my get $id]
      if {$build eq ""} { return "" }
      set build_id [$build prop build_id]
      set app [::domain::App find {id = :id} [dict create id [$build prop app_id]]]
      $build destroy
      set region ""
      if {$app ne ""} {
        set region [$app prop aws_region]
        $app destroy
      }
      my codebuild StopBuild [::sjson::encode dict [dict create id $build_id] -tpl {id str} -indent false] $region
      my refresh $id
    }

    # The builds not finished (job UpdateBuildingApps): how many changed
    method refresh_running {} {
      set n 0
      foreach b [my running] {
        set id [$b prop id]
        $b destroy
        if {[catch {my refresh $id} r]} {
          ${::trails::app::log}::warn "build $id: $r"
        } elseif {$r ne ""} {
          if {[$r prop current_phase] eq "COMPLETED"} { incr n }
          $r destroy
        }
      }
      return $n
    }
  }
}
