namespace eval ::jobs {

  # The builds not finished: their state in CodeBuild, and the apps that end
  # (the job_update_apps_in_building of the old backend)
  oo::class create UpdateBuildingApps {
    ::trails::jobs::Job {
      every 30
      inject {AppBuildService}
    }

    method perform {} {
      set n [$appBuildService refresh_running]
      if {$n} {
        ${::trails::jobs::log}::info "builds: $n finished"
      }
    }
  }
}
