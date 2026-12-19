namespace import ::trails::domain::ActiveRecord

namespace eval ::domain {

  # Users of auth (table app_user): ./app.tcl user add EMAIL -roles admin
  oo::class create User {
    ActiveRecord {
      table_name app_user
      fields {
        id              {{id_ int key}          {json id int}}
        username        {{username_ string}     {json username str}}
        password        {{password_ string}}
        roles           {{roles_ string}        {json roles str}}
        active          {{active_ bool}         {json active bool}}
        totp_secret     {{totp_secret_ string}}
        totp_step       {{totp_step_ int}}
        session_version {{session_version_ int}}
        name            {{name_ string}         {json name str}}
        created_at      {{created_at_ int}}
      }
    }
  }
}
