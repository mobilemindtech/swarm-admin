-- users of auth (::domain::User)
create table app_user (
  id_ int primary key auto_increment,
  username_ varchar(200) not null,
  password_ varchar(255) not null,
  roles_ varchar(255),
  active_ tinyint(1) not null default 1,
  totp_secret_ varchar(64),
  totp_step_ bigint,
  session_version_ int not null default 0,
  name_ varchar(200),
  created_at_ bigint
);
create unique index app_user_username on app_user (username_);

-- down
drop table app_user;
