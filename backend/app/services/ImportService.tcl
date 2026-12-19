namespace import ::trails::services::Service

namespace eval ::services {

  # The apps of the codebuild-app (table apps) into aws_codebuild_apps
  # (bin/import-codebuild-app.tcl). The codebuild-app wins in what cloud4s
  # and the buildspecs use (alias, version, variable, project name); the rest
  # of an app found here stays.
  #
  # An app of the codebuild-app is found here by aws_ecr_repository_name
  # (with two apps of the repository, the one with its alias). Not found: a
  # new app in the stack of stacks (alias -> stack name) or of the default;
  # without a stack it is an orphan, and nothing is imported.
  oo::class create ImportService {
    Service {}

    method domain {} { return ::domain::App }

    # rows: dicts with the columns of apps of the codebuild-app.
    # Returns {actions errors}: actions are {update id ALIAS values} and
    # {create - ALIAS values}; errors are messages
    method plan {rows {stacks {}} {default_stack ""}} {
      set actions {}
      set errors {}
      set seen {}
      foreach row $rows {
        set alias [string trim [dict getdef $row alias ""]]
        set repo [string trim [dict getdef $row aws_ecr_repository_name ""]]
        if {$alias eq "" || $repo eq ""} {
          lappend errors "app [dict getdef $row id ?]: alias and aws_ecr_repository_name are required"
          continue
        }
        if {[string tolower $alias] in $seen} {
          lappend errors "alias $alias: twice in the codebuild-app"
          continue
        }
        lappend seen [string tolower $alias]

        set values [dict create \
          alias $alias \
          version_tag [string trim [dict getdef $row version_tag ""]] \
          stack_var_name [string trim [dict getdef $row variable_name ""]]]
        set project [string trim [dict getdef $row aws_code_build_project_name ""]]
        if {$project ne "" && $project ne "null"} {
          dict set values aws_project_name $project
        }

        set found [::domain::App find_all {aws_ecr_repository_name = :r} [dict create r $repo] -orderby {id}]
        if {[llength $found] > 1} {
          set same {}
          foreach a $found {
            if {[string equal -nocase [$a prop alias] $alias]} { lappend same [$a prop id] }
          }
          foreach a $found { $a destroy }
          if {[llength $same] != 1} {
            lappend errors "alias $alias: [llength $found] apps here with the repository $repo and none with this alias"
            continue
          }
          lappend actions [list update [lindex $same 0] $alias $values]
          continue
        }
        if {[llength $found] == 1} {
          set id [[lindex $found 0] prop id]
          [lindex $found 0] destroy
          lappend actions [list update $id $alias $values]
          continue
        }

        set stack_name [dict getdef $stacks $alias $default_stack]
        if {$stack_name eq ""} {
          lappend errors "alias $alias: not here (repository $repo) and without a stack: -stack $alias=NAME or -default-stack NAME"
          continue
        }
        set stack [::domain::Stack find {name = :n} [dict create n $stack_name]]
        if {$stack eq ""} {
          lappend errors "alias $alias: stack $stack_name does not exist"
          continue
        }
        set account [string trim [dict getdef $row aws_account_id ""]]
        set region [string trim [dict getdef $row aws_region ""]]
        dict set values stack_id [$stack prop id]
        $stack destroy
        dict set values aws_ecr_repository_name $repo
        dict set values aws_account_id $account
        dict set values aws_region $region
        dict set values aws_url "$account.dkr.ecr.$region.amazonaws.com"
        dict set values code_base [string trim [dict getdef $row code_base ""]]
        if {![dict exists $values aws_project_name]} {
          dict set values aws_project_name $alias
        }
        lappend actions [list create - $alias $values]
      }
      list $actions $errors
    }

    # All the actions or none (validation of the apps included). Returns the
    # ids, in the order of the actions
    method apply {actions} {
      set apps [::trails::di::get AppService]
      set ids {}
      my with_transaction {
        foreach a $actions {
          lassign $a kind id alias values
          if {$kind eq "update"} {
            set e [$apps change $id $values]
          } else {
            set e [$apps add $values]
          }
          lappend ids [$e prop id]
          $e destroy
        }
      }
      return $ids
    }
  }
}
