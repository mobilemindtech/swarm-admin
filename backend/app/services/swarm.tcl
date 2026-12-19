# Helpers of the services (loaded before the services: alphabetical order,
# and this file has no class)

namespace eval ::swarm {

  # Local time, as the columns datetime of the old backend
  proc now {} {
    clock format [clock seconds] -format "%Y-%m-%d %H:%M:%S"
  }

  # values without the keys whose value is empty: a new row gets NULL in
  # them (an insert of tcldb writes '' for a present field, which a
  # datetime column of MySQL refuses)
  proc drop_empty {values args} {
    foreach k $args {
      if {[dict exists $values $k] && [dict get $values $k] eq ""} {
        dict unset values $k
      }
    }
    return $values
  }

  # The next or the previous version: one unit of the last decimal place,
  # keeping the places (the rule of the codebuild-app API, without floats):
  #   1.09 +1 -> 1.10    1.9 +1 -> 2.0    1.009 +1 -> 1.010    2.0 -1 -> 1.9
  # Like the codebuild-app, a version without a dot steps by 10^-len:
  #   2 +1 -> 2.1    10 +1 -> 10.01
  proc version_step {version delta} {
    set version [string trim $version]
    if {![regexp {^([0-9]+)(?:\.([0-9]+))?$} $version -> int frac]} {
      return -code error -errorcode {SWARM VERSION} "invalid version \"$version\" (expected digits and one dot, as 1.09)"
    }
    set places [expr {$frac eq "" ? [string length $int] : [string length $frac]}]
    if {$places < 1 || $places > 3} {
      return -code error -errorcode {SWARM VERSION} "version \"$version\": 1 to 3 decimal places"
    }
    set scale [expr {10 ** $places}]
    set value [expr {[scan $int %d] * $scale + ($frac eq "" ? 0 : [scan $frac %d])}]
    incr value $delta
    if {$value < 0} {
      return -code error -errorcode {SWARM VERSION} "version \"$version\" cannot go below zero"
    }
    format "%d.%0*d" [expr {$value / $scale}] $places [expr {$value % $scale}]
  }
}
