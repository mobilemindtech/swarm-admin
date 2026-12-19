-- the build id of CodeBuild is "<project>:<uuid>" (37 characters plus the
-- project name), more than 50; the logs only exist some seconds after
-- StartBuild, and the start time comes with it
alter table aws_codebuild_app_builds
  modify build_id varchar(255) not null,
  modify logs_group_name varchar(255) null,
  modify logs_strem_name varchar(255) null,
  modify start_time datetime null,
  modify current_phase varchar(50) not null default 'SUBMITTED',
  modify build_status varchar(50) not null default 'IN_PROGRESS';
create index aws_codebuild_app_builds_build_id on aws_codebuild_app_builds (build_id);

-- down
drop index aws_codebuild_app_builds_build_id on aws_codebuild_app_builds;
alter table aws_codebuild_app_builds
  modify build_id varchar(50) not null,
  modify logs_group_name varchar(50) not null,
  modify logs_strem_name varchar(50) not null,
  modify start_time datetime not null,
  modify current_phase varchar(50) not null,
  modify build_status varchar(50) not null;
