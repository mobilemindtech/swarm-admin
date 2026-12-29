namespace import ::trails::domain::ActiveRecord

# The tables come from the old backend (app/migrations/001_initial.sql): the
# columns keep their names. The json part of each field is the name the SPA
# (frontend/src/main/scala/com/swarm/models/models.scala) reads and sends.

namespace eval ::domain {

  # A docker stack: the compose (content) deployed by docker stack deploy
  # (name is an argument of that exec, where >file would be a redirection)
  oo::class create Stack {
    ActiveRecord {
      table_name stacks
      fields {
        id         {{id int key}             {json id int}}
        name       {{name string}            {json name str}}
        content    {{content string}         {json content str}}
        enabled    {{enabled bool}           {json enabled bool}}
        created_at {{created_at datetime}    {json createdAt str}}
        updated_at {{updated_at datetime}    {json updated_at str}}
      }
      validate {
        name    {required {max_length 100} {format {^[A-Za-z0-9][A-Za-z0-9_.-]*$}} {unique -nocase}}
        content {required}
      }
      has_many {
        apps {class App fk stack_id}
      }
    }
  }

  # An app built by AWS CodeBuild into an ECR image, used by a stack
  # (stack_var_name in the compose is replaced by version_tag on deploy).
  # alias is the key of the cloud4s CLI and of the codebuild-app API.
  # The formats: these values go to a shell (/env/:app_name, in the
  # buildspecs) and to the host names of AWS.
  oo::class create App {
    ActiveRecord {
      table_name aws_codebuild_apps
      fields {
        id                      {{id int key}                       {json id int}}
        alias                   {{alias string}                     {json alias str}}
        stack_var_name          {{stack_var_name string}            {json stackVarName str}}
        version_tag             {{version_tag string}               {json versionTag str}}
        aws_ecr_repository_name {{aws_ecr_repository_name string}   {json awsEcrRepositoryName str}}
        aws_account_id          {{aws_account_id string}            {json awsAccountId str}}
        aws_region              {{aws_region string}                {json awsRegion str}}
        aws_url                 {{aws_url string}                   {json awsUrl str}}
        aws_project_name        {{aws_project_name string}          {json awsProjectName str}}
        code_base               {{code_base string}                 {json codeBase str}}
        build_vars              {{build_vars string}                {json buildVars str}}
        stack_id                {{stack_id int}                     {json stackId int}}
        building                {{building bool}                    {json building bool}}
        last_build_at           {{last_build_at datetime}           {json lastBuildAt str}}
        created_at              {{created_at datetime}              {json createdAt str}}
        updated_at              {{updated_at datetime}              {json updatedAt str}}
      }
      validate {
        alias                   {required {max_length 100} {format {^[A-Za-z0-9_.-]+$}} {unique -nocase}}
        stack_var_name          {required {max_length 50}}
        version_tag             {required {max_length 50}}
        aws_ecr_repository_name {required {max_length 50} {format {^[A-Za-z0-9][A-Za-z0-9_./-]*$}}}
        aws_account_id          {required {max_length 100} {format {^[0-9]+$}}}
        aws_region              {required {max_length 100} {format {^[a-z]+(-[a-z]+)+-[0-9]+$}}}
        aws_url                 {required {max_length 200}}
        aws_project_name        {required {max_length 100}}
        code_base               {required {max_length 100} {format {^[A-Za-z0-9_./:@%+=,~-]+$}}}
        build_vars              {{max_length 200}}
        stack_id                {required}
      }
      belongs_to {
        stack {class Stack fk stack_id}
      }
      has_many {
        builds {class AppBuild fk aws_codebuild_app_id}
      }
    }
  }

  # A build of an app in AWS CodeBuild (logs_strem_name: the column has
  # this name since the first schema)
  oo::class create AppBuild {
    ActiveRecord {
      table_name aws_codebuild_app_builds
      fields {
        id                   {{id int key}                    {json id int}}
        app_id               {{aws_codebuild_app_id int}      {json awsCodebuildAppId int}}
        build_id             {{build_id string}               {json buildId str}}
        logs_group_name      {{logs_group_name string}        {json logsGroupName str}}
        logs_stream_name     {{logs_strem_name string}        {json logsStreamName str}}
        logs_deep_link       {{logs_deep_link string}         {json logsDeepLink str}}
        start_time           {{start_time datetime}           {json startTime str}}
        end_time             {{end_time datetime}             {json endTime str}}
        current_phase        {{current_phase string}          {json currentPhase str}}
        build_status         {{build_status string}           {json buildStatus str}}
        app_version_tag      {{app_version_tag string}        {json appVersionTag str}}
        created_at           {{created_at datetime}           {json createdAt str}}
        updated_at           {{updated_at datetime}           {json updatedAt str}}
      }
      belongs_to {
        app {class App fk app_id}
      }
    }
  }

  # A report in S3 shown by the SPA (type: the kind of chart)
  oo::class create Stat {
    ActiveRecord {
      table_name stats
      fields {
        id          {{id int key}             {json id int}}
        description {{description string}     {json description str}}
        aws_s3_uri  {{aws_s3_uri string}      {json aws_s3_uri str}}
        type        {{type string}            {json type str}}
        created_at  {{created_at datetime}    {json createdAt str}}
        updated_at  {{updated_at datetime}    {json updatedAt str}}
      }
      validate {
        description {required {max_length 50}}
        aws_s3_uri  {required {max_length 200} {format {^s3://}}}
        type        {required {max_length 50}}
      }
    }
  }
}
