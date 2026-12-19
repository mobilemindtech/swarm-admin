namespace import ::trails::services::Service

namespace eval ::services {

  oo::class create AppService {
    Service {}

    # building and last_build_at are of the builds, not of the forms
    method Managed {} {
      return {id building last_build_at created_at updated_at}
    }

    method all {} {
      my list {} {} -orderby {alias}
    }

    method of_stack {stack_id} {
      my list {stack_id = :s} [dict create s $stack_id] -orderby {alias}
    }

    method building {} {
      my list {building = 1}
    }

    method by_alias {alias} {
      my find {lower(alias) = lower(:a)} [dict create a $alias]
    }

    method by_repository {name} {
      my find {aws_ecr_repository_name = :n} [dict create n $name]
    }

    method validate {app} {
      set stack [$app prop stack_id]
      if {$stack ne "" && ![::domain::Stack exists {id = :id} [dict create id $stack]]} {
        ::trails::services::invalid [dict create stack_id "stack $stack does not exist"]
      }
      if {[catch {::swarm::version_step [$app prop version_tag] 0} err]} {
        ::trails::services::invalid [dict create version_tag $err]
      }
    }

    method add {values} {
      set now [::swarm::now]
      set values [dict remove $values {*}[my Managed]]
      my create [dict merge $values [dict create building 0 created_at $now updated_at $now]]
    }

    method change {id values} {
      set values [dict remove $values {*}[my Managed]]
      my update $id [dict merge $values [dict create updated_at [::swarm::now]]]
    }

    # The app and its builds: 1, 0 when there is none
    method remove {id} {
      if {![my exists {id = :id} [dict create id $id]]} { return 0 }
      $::tcldb::ds delete aws_codebuild_app_builds [list aws_codebuild_app_id $id]
      my delete $id
    }

    # A copy of the app with a new alias (alias-copy, alias-copy-2...);
    # "" when there is no such app
    method clone {id} {
      set app [my get $id]
      if {$app eq ""} { return "" }
      try {
        set values [dict remove [$app to_dict] {*}[my Managed]]
      } finally {
        $app destroy
      }
      set base [dict get $values alias]-copy
      set alias $base
      set n 1
      while {[::domain::App exists {lower(alias) = lower(:a)} [dict create a $alias]]} {
        set alias $base-[incr n]
      }
      dict set values alias $alias
      my add $values
    }

    # The version one step up (+1) or down (-1): {app previous_version
    # previous_updated_at}, "" when there is no app with the alias
    method step_version {alias delta} {
      set app [my by_alias $alias]
      if {$app eq ""} { return "" }
      set previous [$app prop version_tag]
      set previous_at [$app prop updated_at]
      try {
        $app prop version_tag [::swarm::version_step $previous $delta]
        $app prop updated_at [::swarm::now]
        my save $app
      } on error {err opts} {
        $app destroy
        return -options $opts $err
      }
      list $app $previous $previous_at
    }

    # POST /api/app/update/alias of the codebuild-app (that one swapped the
    # two: set alias = from where alias = to). Rows changed: 0 or 1
    method rename_alias {from to} {
      my Set_by_alias $from alias $to
    }

    # POST /api/app/update/codebuild-project-name
    method set_project_name {alias name} {
      my Set_by_alias $alias aws_project_name $name
    }

    method Set_by_alias {alias field value} {
      set app [my by_alias $alias]
      if {$app eq ""} { return 0 }
      try {
        $app prop $field $value
        $app prop updated_at [::swarm::now]
        my save $app
      } finally {
        $app destroy
      }
      return 1
    }
  }
}
