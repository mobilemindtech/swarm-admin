#!/usr/bin/env tclsh9.0
# Spike: AWS APIs over HTTPS with Signature V4 (no aws CLI).
#
#   tclsh9.0 spikes/aws_sigv4.tcl selftest
#       checks the signer against the vectors of the AWS SigV4 test suite
#   tclsh9.0 spikes/aws_sigv4.tcl codebuild ?REGION? ?PROJECT?
#       real calls: ListProjects and, with PROJECT, ListBuildsForProject +
#       BatchGetBuilds of the last build. Credentials: AWS_ACCESS_KEY_ID /
#       AWS_SECRET_ACCESS_KEY / AWS_SESSION_TOKEN, else the credentials file
#       (AWS_SHARED_CREDENTIALS_FILE or ~/.aws/credentials, AWS_PROFILE).
#
# SHA-256 and HMAC from OpenSSL's libcrypto through tjit's FFI (the same
# library Trails uses for its own crypto).

package require Tcl 9
package require tjit
package require http
package require tls

http::register https 443 [list ::tls::socket -autoservername true]

namespace eval ::aws {
  variable loaded 0

  proc Load {} {
    variable loaded
    if {$loaded} return
    tjit::ffi::lib aws_crypto {libcrypto.so.3 libcrypto.so libcrypto.3.dylib libcrypto.dylib}
    tjit::ffi::func aws_crypto EVP_sha256 {} pointer
    tjit::ffi::func aws_crypto EVP_Digest \
      {data:bytes count:size_t md:bytes[64]:out size:uint:out type:pointer impl:intptr} int
    tjit::ffi::func aws_crypto HMAC \
      {md:pointer key:bytes keylen:int data:bytes n:ulong out:bytes[64]:out outlen:uint:out} pointer
    set loaded 1
  }

  proc Bytes {s} {
    # byte arrays as they are, text as UTF-8
    if {[string is ascii $s] || ![regexp {[^\x00-\xff]} $s]} {
      return [encoding convertto iso8859-1 $s]
    }
    encoding convertto utf-8 $s
  }

  proc sha256 {data} {
    Load
    set data [Bytes $data]
    if {[EVP_Digest $data [string length $data] out n [EVP_sha256] 0] != 1} { error "EVP_Digest failed" }
    string range $out 0 [expr {$n - 1}]
  }

  proc hmac {key data} {
    Load
    set key [Bytes $key]; set data [Bytes $data]
    HMAC [EVP_sha256] $key [string length $key] $data [string length $data] out n
    string range $out 0 [expr {$n - 1}]
  }

  proc hex {b} { binary encode hex $b }

  # RFC 3986, as SigV4 wants (each byte, unreserved kept)
  proc uri_encode {s {slash 1}} {
    set out ""
    foreach c [split [encoding convertto utf-8 $s] ""] {
      if {[regexp {[A-Za-z0-9_.~-]} $c] || ($c eq "/" && !$slash)} {
        append out $c
      } else {
        append out [format %%%02X [scan $c %c]]
      }
    }
    return $out
  }

  # Signs a request. headers: dict (any case). Returns the headers to send
  # (with Authorization, X-Amz-Date, X-Amz-Security-Token when there is one).
  #   creds: dict {access_key secret_key ?session_token?}
  #   query: dict of parameters (not encoded)
  proc sign {method host path query headers payload region service creds {amzdate ""}} {
    if {$amzdate eq ""} { set amzdate [clock format [clock seconds] -format %Y%m%dT%H%M%SZ -timezone :UTC] }
    set date [string range $amzdate 0 7]
    dict set headers host $host
    dict set headers x-amz-date $amzdate
    if {[dict getdef $creds session_token ""] ne ""} {
      dict set headers x-amz-security-token [dict get $creds session_token]
    }
    # canonical headers: lower-case names, trimmed values, sorted
    set canon {}
    dict for {k v} $headers {
      dict set canon [string tolower $k] [regsub -all {\s+} [string trim $v] " "]
    }
    set names [lsort [dict keys $canon]]
    set ch ""
    foreach n $names { append ch "$n:[dict get $canon $n]\n" }
    set signed [join $names ";"]
    # canonical query
    set qs {}
    dict for {k v} $query { lappend qs [list [uri_encode $k] [uri_encode $v]] }
    set cq [join [lmap p [lsort -index 0 [lsort -index 1 $qs]] {join $p =}] &]
    set cpath [uri_encode [expr {$path eq "" ? "/" : $path}] 0]
    set phash [hex [sha256 $payload]]
    set creq "$method\n$cpath\n$cq\n$ch\n$signed\n$phash"
    set scope "$date/$region/$service/aws4_request"
    set sts "AWS4-HMAC-SHA256\n$amzdate\n$scope\n[hex [sha256 $creq]]"
    set k [hmac "AWS4[dict get $creds secret_key]" $date]
    set k [hmac $k $region]
    set k [hmac $k $service]
    set k [hmac $k aws4_request]
    set sig [hex [hmac $k $sts]]
    dict set headers authorization \
      "AWS4-HMAC-SHA256 Credential=[dict get $creds access_key]/$scope, SignedHeaders=$signed, Signature=$sig"
    return $headers
  }

  # ---- credentials --------------------------------------------------------
  proc credentials {} {
    if {[info exists ::env(AWS_ACCESS_KEY_ID)] && [info exists ::env(AWS_SECRET_ACCESS_KEY)]} {
      return [dict create access_key $::env(AWS_ACCESS_KEY_ID) secret_key $::env(AWS_SECRET_ACCESS_KEY) \
                session_token [expr {[info exists ::env(AWS_SESSION_TOKEN)] ? $::env(AWS_SESSION_TOKEN) : ""}]]
    }
    set file [expr {[info exists ::env(AWS_SHARED_CREDENTIALS_FILE)] ? $::env(AWS_SHARED_CREDENTIALS_FILE) : "$::env(HOME)/.aws/credentials"}]
    set profile [expr {[info exists ::env(AWS_PROFILE)] ? $::env(AWS_PROFILE) : "default"}]
    if {[file readable $file]} {
      set f [open $file]; set lines [split [read $f] \n]; close $f
      set cur ""; set d {}
      foreach l $lines {
        set l [string trim $l]
        if {[regexp {^\[(.+)\]$} $l -> cur]} continue
        if {$cur eq $profile && [regexp {^([^=]+?)\s*=\s*(.*)$} $l -> k v]} { dict set d $k $v }
      }
      if {[dict exists $d aws_access_key_id]} {
        return [dict create access_key [dict get $d aws_access_key_id] secret_key [dict get $d aws_secret_access_key] \
                  session_token [dict getdef $d aws_session_token ""]]
      }
    }
    # (in the server: EC2 instance role through IMDSv2 comes here)
    error "no AWS credentials (env or $file \[$profile\])"
  }

  # ---- JSON 1.1 protocol (CodeBuild, Logs, ECR...) -------------------------
  # target: e.g. CodeBuild_20161006.ListProjects; body: JSON text
  proc json_call {service target region body} {
    set host "$service.$region.amazonaws.com"
    set headers [dict create content-type application/x-amz-json-1.1 x-amz-target $target]
    set headers [sign POST $host / {} $headers $body $region $service [credentials]]
    dict unset headers host
    set hl {}
    dict for {k v} $headers { if {$k ne "content-type"} { lappend hl $k $v } }
    set tok [http::geturl https://$host/ -method POST -type application/x-amz-json-1.1 \
               -headers $hl -query [encoding convertto utf-8 $body] -timeout 15000]
    try {
      set code [http::ncode $tok]
      set data [encoding convertfrom -profile replace utf-8 [http::data $tok]]
    } finally {
      http::cleanup $tok
    }
    list $code $data
  }
}

# ---------------------------------------------------------------------------
proc selftest {} {
  # AWS SigV4 test suite (aws-sig-v4-test-suite): same credentials and date
  set creds {access_key AKIDEXAMPLE secret_key wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY}
  set ok 1
  foreach {name method path query payload expected} {
    get-vanilla GET / {} "" 5fa00fa31553b73ebf1942676e86291e8372ff2a2260956d9b8aae1d763fbf31
    post-vanilla POST / {} "" 5da7c1a2acd57cee7505fc6676e4e544621c30862966e37dddb68e92efbe5d6b
    get-vanilla-query-order-key-case GET / {Param2 value2 Param1 value1} "" b97d918cfa904a5beff61c982a1b6f458b799221646efd99d3219ec94cdf2500
  } {
    set h [::aws::sign $method example.amazonaws.com $path $query {} $payload us-east-1 service $creds 20150830T123600Z]
    regexp {Signature=([0-9a-f]+)} [dict get $h authorization] -> sig
    set r [expr {$sig eq $expected ? "ok" : "FAIL (got $sig)"}]
    if {$sig ne $expected} { set ok 0 }
    puts "  $name: $r"
  }
  # known digests
  set e3 e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855
  puts "  sha256(\"\"): [expr {[::aws::hex [::aws::sha256 ""]] eq $e3 ? "ok" : "FAIL"}]"
  return $ok
}

if {[info script] eq $::argv0} {
  switch -- [lindex $argv 0] {
    codebuild {
      package require json
      set region [expr {[llength $argv] > 1 ? [lindex $argv 1] : "us-east-1"}]
      set t [clock milliseconds]
      lassign [::aws::json_call codebuild CodeBuild_20161006.ListProjects $region {{"sortBy":"NAME"}}] code body
      puts "ListProjects -> $code ([expr {[clock milliseconds]-$t}] ms)"
      if {$code != 200} { puts "  $body"; exit 1 }
      set projects [dict get [::json::json2dict $body] projects]
      puts "  [llength $projects] project(s): [join [lrange $projects 0 9] {, }][expr {[llength $projects] > 10 ? ", ..." : ""}]"
      if {[llength $argv] > 2} {
        set project [lindex $argv 2]
        lassign [::aws::json_call codebuild CodeBuild_20161006.ListBuildsForProject $region "{\"projectName\":\"$project\",\"sortOrder\":\"DESCENDING\"}"] code body
        puts "ListBuildsForProject $project -> $code"
        set ids [dict getdef [::json::json2dict $body] ids {}]
        if {[llength $ids]} {
          lassign [::aws::json_call codebuild CodeBuild_20161006.BatchGetBuilds $region "{\"ids\":\[\"[lindex $ids 0]\"\]}"] code body
          set b [lindex [dict get [::json::json2dict $body] builds] 0]
          puts "BatchGetBuilds -> $code: [dict get $b id] phase=[dict get $b currentPhase] status=[dict get $b buildStatus]"
          if {[dict exists $b logs groupName]} {
            puts "  logs: [dict get $b logs groupName] / [dict get $b logs streamName]"
          }
        }
      }
      # error path: an invalid target gives a structured JSON error
      lassign [::aws::json_call codebuild CodeBuild_20161006.BatchGetBuilds $region {{"ids":[]}}] code body
      puts "BatchGetBuilds (ids vazio) -> $code: [string range $body 0 160]"
    }
    default {
      puts "selftest (AWS SigV4 test suite):"
      exit [expr {![selftest]}]
    }
  }
}
