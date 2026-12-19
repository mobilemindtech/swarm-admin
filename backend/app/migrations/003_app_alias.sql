-- the alias of an app (the key of the cloud4s CLI and of the codebuild-app
-- API). Existing apps get the ECR repository name (with the id when two apps
-- share the repository); the import from codebuild-app replaces it.
alter table aws_codebuild_apps add column alias varchar(100) null after id;
update aws_codebuild_apps a
  join (select aws_ecr_repository_name n, count(*) c
          from aws_codebuild_apps group by aws_ecr_repository_name) d
    on d.n = a.aws_ecr_repository_name
   set a.alias = if(d.c = 1, a.aws_ecr_repository_name,
                    concat(a.aws_ecr_repository_name, '-', a.id))
 where a.alias is null;
alter table aws_codebuild_apps modify alias varchar(100) not null;
create unique index aws_codebuild_apps_alias on aws_codebuild_apps (alias);

-- down
drop index aws_codebuild_apps_alias on aws_codebuild_apps;
alter table aws_codebuild_apps drop column alias;
