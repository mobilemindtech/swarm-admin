# AWS APIs over HTTPS with Signature V4, without the aws CLI (validated in
# spikes/aws_sigv4.tcl). docs/aws-iam.md has the policy of the user.
#
#   ::aws::json_call codebuild CodeBuild_20161006.BatchGetBuilds REGION BODY
#       -> the answer parsed; error AWS <status> <type> otherwise
#   ::aws::s3_get s3://bucket/key            -> the bytes of the object
#   ::aws::s3_list s3://bucket/prefix        -> the keys
#
# The requests are synchronous and never enter the event loop (a handler of
# tfast must not: http::geturl does, with vwait): a blocking TLS socket,
# with the chain checked against the system CAs and the host name against
# the subjectAltName of the certificate (tls 1.7 checks only the chain).
#
# Credentials: AWS_ACCESS_KEY_ID/AWS_SECRET_ACCESS_KEY(/AWS_SESSION_TOKEN),
# else the credentials file (AWS_SHARED_CREDENTIALS_FILE or ~/.aws/credentials,
# AWS_PROFILE), else the role of the EC2 instance (IMDSv2), kept until 5
# minutes before it expires.

package require tjit
package require tls

namespace eval ::aws {
  variable loaded 0
  variable creds {}
  variable timeout 20000

  proc Load {} {
    variable loaded
    if {$loaded} return
    tjit::ffi::lib aws_crypto {libcrypto.so.3 libcrypto.so libcrypto.3.dylib libcrypto.dylib}
    tjit::ffi::func aws_crypto {EVP_sha256 aws_EVP_sha256} {} pointer
    tjit::ffi::func aws_crypto {EVP_Digest aws_EVP_Digest} \
      {data:bytes count:size_t md:bytes[64]:out size:uint:out type:pointer impl:intptr} int
    tjit::ffi::func aws_crypto {HMAC aws_HMAC} \
      {md:pointer key:bytes keylen:int data:bytes n:ulong out:bytes[64]:out outlen:uint:out} pointer
    set loaded 1
  }

  proc Error {status type message} {
    return -code error -level 2 -errorcode [list AWS $status $type] $message
  }

  proc region {} { ::swarm::cfg_or aws region us-east-1 }

  # ---- crypto

  proc Bytes {s} {
    if {![regexp {[^\x00-\xff]} $s]} { return [encoding convertto iso8859-1 $s] }
    encoding convertto utf-8 $s
  }

  proc sha256 {data} {
    Load
    set data [Bytes $data]
    if {[aws_EVP_Digest $data [string length $data] out n [aws_EVP_sha256] 0] != 1} {
      Error 0 Crypto "EVP_Digest failed"
    }
    string range $out 0 [expr {$n - 1}]
  }

  proc hmac {key data} {
    Load
    set key [Bytes $key]
    set data [Bytes $data]
    aws_HMAC [aws_EVP_sha256] $key [string length $key] $data [string length $data] out n
    string range $out 0 [expr {$n - 1}]
  }

  proc hex {b} { binary encode hex $b }

  # RFC 3986, as SigV4 wants
  proc uri_encode {s {slash 1}} {
    set out ""
    foreach c [split [encoding convertto utf-8 $s] ""] {
      if {[regexp {^[A-Za-z0-9_.~-]$} $c] || ($c eq "/" && !$slash)} {
        append out $c
      } else {
        append out [format %%%02X [scan $c %c]]
      }
    }
    return $out
  }

  proc query_string {query} {
    set qs {}
    dict for {k v} $query { lappend qs [list [uri_encode $k] [uri_encode $v]] }
    join [lmap p [lsort -index 0 [lsort -index 1 $qs]] { join $p = }] &
  }

  # The headers to send, with Authorization (SigV4)
  proc sign {method host path query headers payload region service creds {amzdate ""}} {
    if {$amzdate eq ""} {
      set amzdate [clock format [clock seconds] -format %Y%m%dT%H%M%SZ -timezone :UTC]
    }
    set date [string range $amzdate 0 7]
    dict set headers host $host
    dict set headers x-amz-date $amzdate
    if {[dict getdef $creds session_token ""] ne ""} {
      dict set headers x-amz-security-token [dict get $creds session_token]
    }
    set canon {}
    dict for {k v} $headers {
      dict set canon [string tolower $k] [regsub -all {\s+} [string trim $v] " "]
    }
    set names [lsort [dict keys $canon]]
    set ch ""
    foreach n $names { append ch "$n:[dict get $canon $n]\n" }
    set signed [join $names ";"]
    set cpath [uri_encode [expr {$path eq "" ? "/" : $path}] 0]
    set phash [dict getdef $canon x-amz-content-sha256 [hex [sha256 $payload]]]
    set creq "$method\n$cpath\n[query_string $query]\n$ch\n$signed\n$phash"
    set scope "$date/$region/$service/aws4_request"
    set sts "AWS4-HMAC-SHA256\n$amzdate\n$scope\n[hex [sha256 $creq]]"
    set k [hmac "AWS4[dict get $creds secret_key]" $date]
    set k [hmac $k $region]
    set k [hmac $k $service]
    set k [hmac $k aws4_request]
    dict set headers authorization \
      "AWS4-HMAC-SHA256 Credential=[dict get $creds access_key]/$scope, SignedHeaders=$signed, Signature=[hex [hmac $k $sts]]"
    return $headers
  }

  # ---- HTTP(S), blocking

  proc ca_file {} {
    set f [::swarm::cfg_or aws ca_file ""]
    if {$f ne ""} { return $f }
    foreach f {/etc/pki/tls/certs/ca-bundle.crt /etc/ssl/certs/ca-certificates.crt /etc/ssl/cert.pem} {
      if {[file readable $f]} { return $f }
    }
    Error 0 TLS "no CA bundle: set swarm.aws.ca_file"
  }

  proc DerLen {b i} {
    binary scan [string index $b $i] cu l
    if {$l < 0x80} { return [list $l [expr {$i + 1}]] }
    set n [expr {$l & 0x7f}]
    set len 0
    for {set k 1} {$k <= $n} {incr k} {
      binary scan [string index $b [expr {$i + $k}]] cu x
      set len [expr {($len << 8) | $x}]
    }
    list $len [expr {$i + 1 + $n}]
  }

  # The dNSName of the subjectAltName (2.5.29.17) of a PEM certificate
  proc san_names {pem} {
    regsub -all -- {-----[^-]+-----|\s} $pem "" b64
    if {[catch {binary decode base64 $b64} der]} { return {} }
    set i [string first "\x06\x03\x55\x1d\x11" $der]
    if {$i < 0} { return {} }
    incr i 5
    if {[string index $der $i] eq "\x01"} { incr i 3 }
    if {[string index $der $i] ne "\x04"} { return {} }
    lassign [DerLen $der [incr i]] len i
    if {[string index $der $i] ne "\x30"} { return {} }
    lassign [DerLen $der [incr i]] len i
    set end [expr {$i + $len}]
    set names {}
    while {$i < $end} {
      set tag [string index $der $i]
      lassign [DerLen $der [incr i]] l i
      if {$tag eq "\x82"} { lappend names [string range $der $i [expr {$i + $l - 1}]] }
      incr i $l
    }
    return $names
  }

  # RFC 6125: exact, or a wildcard of the first label only
  proc host_matches {host names} {
    set host [string tolower $host]
    set dot [string first . $host]
    foreach n $names {
      set n [string tolower $n]
      if {$n eq $host} { return 1 }
      if {[string match {\*.*} $n] && $dot > 0 && [string range $host $dot end] eq [string range $n 1 end]} {
        return 1
      }
    }
    return 0
  }

  proc Connect {scheme host port} {
    if {$scheme eq "http"} {
      set s [socket $host $port]
    } else {
      set s [tls::socket -autoservername true -require 1 -cafile [ca_file] $host $port]
      try {
        tls::handshake $s
        if {![host_matches $host [san_names [dict get [tls::status $s] certificate]]]} {
          Error 0 TLS "certificate of $host does not match the host name"
        }
      } on error {err opts} {
        catch {close $s}
        return -options $opts $err
      }
    }
    chan configure $s -translation binary -buffering full -blocking 1
    return $s
  }

  # -> {status headers body-bytes}; headers: dict, lower-case names
  proc http {method url {headers {}} {body ""}} {
    if {![regexp {^(https?)://([^/:]+)(?::(\d+))?(/.*)?$} $url -> scheme host port target]} {
      Error 0 HTTP "bad URL: $url"
    }
    if {$port eq ""} { set port [expr {$scheme eq "https" ? 443 : 80}] }
    if {$target eq ""} { set target / }
    set s [Connect $scheme $host $port]
    try {
      set req "$method $target HTTP/1.1\r\nHost: $host\r\nConnection: close\r\nUser-Agent: swarm-adm\r\n"
      dict for {k v} $headers {
        if {[string tolower $k] ni {host connection content-length}} { append req "$k: $v\r\n" }
      }
      set body [Bytes $body]
      if {$body ne "" || $method in {POST PUT}} {
        append req "Content-Length: [string length $body]\r\n"
      }
      append req "\r\n"
      puts -nonewline $s $req$body
      flush $s
      if {[gets $s line] < 0 || ![regexp {^HTTP/1\.[01] (\d{3})} $line -> status]} {
        Error 0 HTTP "no answer from $host"
      }
      set h {}
      while {[gets $s line] >= 0} {
        set line [string trimright $line \r]
        if {$line eq ""} break
        if {[regexp {^([^:]+):\s*(.*)$} $line -> k v]} { dict set h [string tolower $k] $v }
      }
      if {$method eq "HEAD" || $status in {204 304}} {
        set data ""
      } elseif {[string tolower [dict getdef $h transfer-encoding ""]] eq "chunked"} {
        set data ""
        while {[gets $s sz] >= 0} {
          if {[scan [string trim [lindex [split $sz \;] 0]] %x n] != 1 || $n == 0} break
          append data [read $s $n]
          gets $s
        }
      } elseif {[dict exists $h content-length]} {
        set data [read $s [dict get $h content-length]]
      } else {
        set data [read $s]
      }
      list $status $h $data
    } finally {
      close $s
    }
  }

  # ---- credentials

  proc credentials {} {
    variable creds
    if {[dict size $creds] && ([dict getdef $creds expires 0] == 0 || [dict get $creds expires] > [clock seconds] + 300)} {
      return $creds
    }
    set creds [FindCredentials]
    return $creds
  }

  proc forget_credentials {} {
    variable creds
    set creds {}
  }

  proc FindCredentials {} {
    if {[info exists ::env(AWS_ACCESS_KEY_ID)] && [info exists ::env(AWS_SECRET_ACCESS_KEY)]} {
      return [dict create access_key $::env(AWS_ACCESS_KEY_ID) secret_key $::env(AWS_SECRET_ACCESS_KEY) \
        session_token [expr {[info exists ::env(AWS_SESSION_TOKEN)] ? $::env(AWS_SESSION_TOKEN) : ""}] expires 0]
    }
    set file [expr {[info exists ::env(AWS_SHARED_CREDENTIALS_FILE)] ? $::env(AWS_SHARED_CREDENTIALS_FILE)
                    : [file join [expr {[info exists ::env(HOME)] ? $::env(HOME) : "~"}] .aws credentials]}]
    set profile [expr {[info exists ::env(AWS_PROFILE)] ? $::env(AWS_PROFILE) : "default"}]
    if {[file readable $file]} {
      set f [open $file]
      set lines [split [read $f] \n]
      close $f
      set cur ""
      set d {}
      foreach l $lines {
        set l [string trim $l]
        if {[regexp {^\[(.+)\]$} $l -> cur]} continue
        if {$cur eq $profile && [regexp {^([^=]+?)\s*=\s*(.*)$} $l -> k v]} { dict set d $k $v }
      }
      if {[dict exists $d aws_access_key_id]} {
        return [dict create access_key [dict get $d aws_access_key_id] secret_key [dict get $d aws_secret_access_key] \
          session_token [dict getdef $d aws_session_token ""] expires 0]
      }
    }
    if {[::swarm::cfg_or aws imds true]} {
      if {![catch {Imds} c]} { return $c }
    }
    Error 0 NoCredentials "no AWS credentials: AWS_ACCESS_KEY_ID/AWS_SECRET_ACCESS_KEY, $file \[$profile\] or a role of the instance"
  }

  # The role of the EC2 instance, by IMDSv2
  proc Imds {} {
    set base http://169.254.169.254/latest
    lassign [http PUT $base/api/token {X-aws-ec2-metadata-token-ttl-seconds 300}] st h token
    if {$st != 200} { Error $st Imds "IMDS token: $st" }
    set th [list X-aws-ec2-metadata-token $token]
    lassign [http GET $base/meta-data/iam/security-credentials/ $th] st h role
    if {$st != 200} { Error $st Imds "IMDS: no role" }
    set role [lindex [split [string trim $role] \n] 0]
    lassign [http GET $base/meta-data/iam/security-credentials/$role $th] st h body
    if {$st != 200} { Error $st Imds "IMDS credentials: $st" }
    set d [::sjson::json2dict $body]
    set exp [clock scan [string range [dict get $d Expiration] 0 18] -format "%Y-%m-%dT%H:%M:%S" -timezone :UTC]
    dict create access_key [dict get $d AccessKeyId] secret_key [dict get $d SecretAccessKey] \
      session_token [dict get $d Token] expires $exp
  }

  # ---- JSON 1.1 (CodeBuild, CloudWatch Logs, ECR)

  proc json_call {service target region body} {
    # the region is part of the host: another one would get a signed request
    if {![regexp {^[a-z]+(-[a-z]+)+-[0-9]+$} $region]} {
      Error 0 Region "invalid region \"$region\""
    }
    set host "$service.$region.amazonaws.com"
    set headers [dict create content-type application/x-amz-json-1.1 x-amz-target $target]
    set headers [sign POST $host / {} $headers $body $region $service [credentials]]
    lassign [http POST https://$host/ $headers $body] status h data
    set text [encoding convertfrom -profile replace utf-8 $data]
    if {$status != 200} {
      set type Error
      set msg [string trim $text]
      catch {
        set d [::sjson::json2dict $text]
        set type [lindex [split [dict getdef $d __type Error] #] end]
        set msg [dict getdef $d message [dict getdef $d Message $msg]]
      }
      Error $status $type "$target: $msg"
    }
    ::sjson::json2dict $text
  }

  # ---- S3 (REST)

  # s3://bucket/key -> {bucket key}
  proc s3_parse {uri} {
    if {![regexp {^s3://([^/]+)/?(.*)$} $uri -> bucket key]} {
      Error 0 S3 "not an s3:// URI: $uri"
    }
    list $bucket $key
  }

  # A signed S3 request; follows the region of the bucket once
  # (x-amz-bucket-region) -> {status headers body}
  proc s3_request {method bucket path query {region ""}} {
    if {$region eq ""} { set region [region] }
    # dots in the name break the certificate of the virtual host
    if {[string first . $bucket] >= 0} {
      set host s3.$region.amazonaws.com
      set path /$bucket$path
    } else {
      set host $bucket.s3.$region.amazonaws.com
    }
    set empty e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855
    set headers [sign $method $host $path $query [dict create x-amz-content-sha256 $empty] "" $region s3 [credentials]]
    set url https://$host[uri_encode $path 0]
    set qs [query_string $query]
    if {$qs ne ""} { append url ?$qs }
    lassign [http $method $url $headers] status h data
    if {$status in {301 400} && [dict exists $h x-amz-bucket-region] && [dict get $h x-amz-bucket-region] ne $region} {
      return [s3_request $method $bucket [expr {[string first . $bucket] >= 0 ? [string range $path [string length /$bucket] end] : $path}] $query [dict get $h x-amz-bucket-region]]
    }
    if {$status != 200} {
      set code Error
      set msg ""
      regexp {<Code>([^<]*)</Code>} $data -> code
      regexp {<Message>([^<]*)</Message>} $data -> msg
      Error $status $code "s3://$bucket$path: $code $msg"
    }
    list $status $h $data
  }

  proc s3_get {uri} {
    lassign [s3_parse $uri] bucket key
    lindex [s3_request GET $bucket /$key {}] 2
  }

  # The keys under a prefix (ListObjectsV2, all the pages)
  proc s3_list {uri} {
    lassign [s3_parse $uri] bucket prefix
    set keys {}
    set token ""
    while {1} {
      set q [dict create list-type 2 prefix $prefix]
      if {$token ne ""} { dict set q continuation-token $token }
      set xml [encoding convertfrom -profile replace utf-8 [lindex [s3_request GET $bucket / $q] 2]]
      foreach {- k} [regexp -all -inline {<Key>([^<]*)</Key>} $xml] {
        lappend keys [XmlText $k]
      }
      if {![regexp {<NextContinuationToken>([^<]*)</NextContinuationToken>} $xml -> token]} break
      set token [XmlText $token]
    }
    return $keys
  }

  proc XmlText {s} {
    string map {&lt; < &gt; > &quot; \" &apos; ' &amp; &} $s
  }
}
