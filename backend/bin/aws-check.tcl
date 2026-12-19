#!/usr/bin/env tclsh9.0
# Read-only check of the AWS access of this application (the same client and
# credentials as the server):
#
#   bin/aws-check.tcl ?-env dev|prod? ?-project NAME? ?-s3 s3://bucket/prefix?
#
# CodeBuild ListProjects (and the last build of -project), ECR
# GetAuthorizationToken (the token is not shown) and, with -s3, the keys of
# a prefix. Exit 1 when a call fails.

cd [file dirname [file dirname [file normalize [info script]]]]
if {[file exists deps.tcl]} { source deps.tcl }
set local [file normalize ./.tcl]
set ::auto_path [linsert [lsearch -all -inline -not -exact $::auto_path $local] 0 $local]
package require trails

set opts [dict create -env dev -project "" -s3 ""]
foreach {k v} $argv {
  if {![dict exists $opts $k]} { puts stderr "usage: bin/aws-check.tcl ?-env E? ?-project NAME? ?-s3 URI?"; exit 2 }
  dict set opts $k $v
}
::trails::configs::setenv [dict get $opts -env]
::trails::app::boot -migrate 0 -quiet 1

set region [::aws::region]
set failed 0
proc check {name body} {
  set t [clock milliseconds]
  if {[catch {uplevel 1 $body} r]} {
    puts "FAIL $name: $r"
    set ::failed 1
  } else {
    puts "ok   $name ([expr {[clock milliseconds] - $t}] ms): $r"
  }
}

check "credentials" {
  set c [::aws::credentials]
  set k [dict get $c access_key]
  string cat [string range $k 0 3]... [expr {[dict get $c expires] ? "(temporary)" : ""}]
}
check "CodeBuild ListProjects ($region)" {
  set p [dict get [::aws::json_call codebuild CodeBuild_20161006.ListProjects $region {{"sortBy":"NAME"}}] projects]
  string cat "[llength $p] projects"
}
if {[dict get $opts -project] ne ""} {
  check "CodeBuild last build of [dict get $opts -project]" {
    set body [::sjson::encode dict [dict create projectName [dict get $opts -project] sortOrder DESCENDING] -tpl {projectName str sortOrder str} -indent false]
    set ids [dict getdef [::aws::json_call codebuild CodeBuild_20161006.ListBuildsForProject $region $body] ids {}]
    if {![llength $ids]} { return "no builds" }
    set b [[::trails::di::get AppBuildService] fetch_in [lindex $ids 0] $region]
    string cat "[dict get $b id] [dict get $b currentPhase]/[dict get $b buildStatus]"
  }
}
check "ECR GetAuthorizationToken" {
  set d [lindex [dict get [::aws::json_call ecr AmazonEC2ContainerRegistry_V20150921.GetAuthorizationToken $region {{}}] authorizationData] 0]
  dict get $d proxyEndpoint
}
if {[dict get $opts -s3] ne ""} {
  check "S3 list [dict get $opts -s3]" {
    set keys [::aws::s3_list [dict get $opts -s3]]
    string cat "[llength $keys] keys: [lrange $keys 0 4]"
  }
}
exit $failed
