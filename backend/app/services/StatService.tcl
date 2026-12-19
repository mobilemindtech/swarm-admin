namespace import ::trails::services::Service

namespace eval ::services {

  oo::class create StatService {
    Service {}

    method all {} {
      my list {} {} -orderby {description}
    }

    method add {values} {
      set now [::swarm::now]
      set values [dict remove $values id created_at updated_at]
      my create [dict merge $values [dict create created_at $now updated_at $now]]
    }

    method change {id values} {
      set values [dict remove $values id created_at updated_at]
      my update $id [dict merge $values [dict create updated_at [::swarm::now]]]
    }

    # Rows of the collectors (POST /api/stats/feed?table=T&columns=a,b):
    # only the tables stats_* of the database and their columns; the values
    # are bound, never put in the SQL. Returns how many rows
    method feed {table columns rows} {
      if {![regexp {^stats_[a-z_]+$} $table]} {
        ::trails::services::invalid [dict create table "invalid table $table"]
      }
      set known [my Columns $table]
      if {![llength $known]} {
        ::trails::services::invalid [dict create table "unknown table $table"]
      }
      set columns [lmap c [split $columns ,] { string trim $c }]
      foreach c $columns {
        if {$c ni $known || $c in {id}} {
          ::trails::services::invalid [dict create columns "invalid column $c of $table"]
        }
      }
      set cols [join [lmap c $columns { string cat ` $c ` }] ", "]
      set params [join [lmap c $columns { string cat :p_ $c }] ", "]
      set sql "INSERT INTO $table ($cols) VALUES ($params)"
      set n 0
      $::tcldb::ds run_tx [list apply {{sql columns rows conn} {
        foreach row $rows {
          set p [dict create]
          foreach c $columns {
            if {![dict exists $row $c]} {
              ::trails::services::invalid [dict create $c "missing $c in a row"]
            }
            dict set p p_$c [dict get $row $c]
          }
          $::tcldb::ds exec $sql $p -transaction $conn
        }
      }} $sql $columns $rows]
      return [llength $rows]
    }

    # The columns of a table of this database ({} when there is none)
    method Columns {table} {
      set rows [$::tcldb::ds select {
        select column_name from information_schema.columns
         where table_schema = database() and table_name = :t
      } [dict create t $table]]
      lmap r $rows { lindex $r 0 }
    }
    # The content of the report in S3 (text): s3://b/dir/name, or
    # s3://b/dir/prefix* for all the objects of dir that start with prefix,
    # one after the other (as the old backend)
    method content {stat} {
      set uri [$stat prop aws_s3_uri]
      set star [string first * $uri]
      if {$star < 0} {
        return [encoding convertfrom -profile replace utf-8 [::aws::s3_get $uri]]
      }
      set base [string range $uri 0 $star-1]
      lassign [::aws::s3_parse $base] bucket prefix
      set dir [string range $prefix 0 [string last / $prefix]]
      set parts {}
      foreach key [lsort [::aws::s3_list s3://$bucket/$dir]] {
        if {[string match "$prefix*" $key] && ![string match */ $key]} {
          lappend parts [string trimright [encoding convertfrom -profile replace utf-8 [::aws::s3_get s3://$bucket/$key]] \n]
        }
      }
      join $parts \n
    }

    # Lines "timestamp,label,value,total" -> [{timestamp label value total}]
    # (the timestamp with a "_" at the end, as the SPA got it)
    method line_chart {text} {
      set out {}
      foreach line [split $text \n] {
        set f [split [string trim $line] ,]
        if {[llength $f] < 4 || ![string is double -strict [lindex $f 2]] || ![string is double -strict [lindex $f 3]]} continue
        lappend out [dict create timestamp "[lindex $f 0]_" label [lindex $f 1] \
          value [expr {double([lindex $f 2])}] total [expr {double([lindex $f 3])}]]
      }
      return $out
    }

    # Lines "label,value,total" -> [{label value total}]
    method pie_chart {text} {
      set out {}
      foreach line [split $text \n] {
        set f [split [string trim $line] ,]
        if {[llength $f] < 3 || ![string is double -strict [lindex $f 1]] || ![string is double -strict [lindex $f 2]]} continue
        lappend out [dict create label [lindex $f 0] value [expr {double([lindex $f 1])}] total [expr {double([lindex $f 2])}]]
      }
      return $out
    }
  }
}
