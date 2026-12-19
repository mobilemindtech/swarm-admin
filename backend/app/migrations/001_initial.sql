-- initial schema (resources/db.sql of the old backend): idempotent, the
-- production database already has these tables



create table if not exists `stacks`(
	id int not null primary key auto_increment,
	name varchar(100) not null unique,
	content longtext not null,
	enabled tinyint(1) not null,
	created_at datetime not null,
	updated_at datetime not null
);

create table if not exists `aws_codebuild_apps` (
  id int not null auto_increment primary key,
  stack_var_name varchar(50) not null,
  version_tag varchar(50) not null,
  aws_ecr_repository_name varchar(50) not null,
  aws_account_id varchar(100) not null,
  aws_region varchar(100) not null,
  aws_url varchar(200) not null,
  aws_project_name varchar(100) not null,
  code_base varchar(100) not null,
  build_vars varchar(200),
  stack_id int not null,
  building tinyint not null,
  last_build_at datetime,
  created_at datetime not null,
  updated_at datetime not null,
  foreign key (stack_id) references stacks(id)   
);

create table if not exists `aws_codebuild_app_builds` (
  id int not null auto_increment primary key,
  aws_codebuild_app_id int not null,
  build_id varchar(50) not null,
  logs_group_name varchar(50) not null,
  logs_strem_name varchar(50) not null,
  logs_deep_link text,
  start_time datetime not null,
  end_time datetime,
  current_phase varchar(50) not null,
  build_status varchar(50) not null,  
  app_version_tag varchar(50) not null,     
  created_at datetime not null,
  updated_at datetime not null,
  foreign key (aws_codebuild_app_id) references aws_codebuild_apps(id)  
);

create table if not exists `stats` (
  id int not null auto_increment primary key,
  description varchar(50) not null,
  aws_s3_uri varchar(200) not null,
  type varchar(50) not null,
  created_at datetime not null,
  updated_at datetime not null
);

create table if not exists `stats_docker` (
  id int not null auto_increment primary key,
  hostname varchar(50) not null,
  service_name varchar(50) not null,
  cpu_usage decimal(12,2) not null,
  mem_usage decimal(12,2) not null,
  mem_usage_perc decimal(12,2) not null,
  created_at datetime not null default now()
);

create table if not exists `stats_mysql_conn_count` (
  id int not null auto_increment primary key,
  `database` varchar(50) not null,
  `user` varchar(50) not null,
  `value` int not null,
  `max_time` bigint not null,
  `created_at` datetime not null default now()
);

create table if not exists `stats_mysql_slow_queries` (
  id int not null auto_increment primary key,
  `database` varchar(50) not null,
  `user` varchar(50) not null,
  `time` bigint not null,
  `lock_time` int not null,
  `rows_sent` bigint not null,
  `rows_examined` bigint not null,
  `query` text  not null,
  created_at datetime not null default now()
);

create table if not exists `stats_disk_usage` (
  id int not null auto_increment primary key,
  hostname varchar(50) not null,
  volume varchar(50) not null,
  used int not null,
  available bigint not null,
  created_at datetime not null default now()
);


create table if not exists `stats_mem_usage` (
  id int not null auto_increment primary key,
  hostname varchar(50) not null,
  total int not null,
  free bigint not null,
  available bigint not null,
  in_use bigint not null,
  in_use_perc bigint not null,
  swap_total int not null,
  swap_free bigint not null,
  swap_available bigint not null,
  created_at datetime not null default now()
);

create table if not exists `stats_sites` (
  id int not null auto_increment primary key,
  site varchar(50) not null,
  url text not null,
  `time` int not null,
  tenant_id int not null,
  tenant_name varchar(100) not null,
  tenant_free tinyint(1) not null,
  created_at datetime not null default now()
);

create table if not exists `stats_cpu_usage` (
  id int not null auto_increment primary key,
  hostname varchar(50) not null,
  value int not null,
  created_at datetime not null default now()
);

create table if not exists `stats_process_usage` (
  id int not null auto_increment primary key,
  hostname varchar(50) not null,
  process_name varchar(100) not null,
  mem int not null,
  cpu int not null,
  created_at datetime not null default now()
);
