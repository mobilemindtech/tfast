# response.tcl -- the response: a typed record, render that makes one, and
# the `resp` ensemble that reads and changes it.
#
# A response is a value: `resp header $resp X 1` returns the new response,
# which suits a leave middleware, whose result is the response.

package require tjit

namespace eval ::tfast::http {

  namespace import ::tjit::data::record
  namespace export Response parse_response

  # status   the HTTP status
  # headers  list of names and values (a name may repeat: Set-Cookie)
  # body     text, bytes, a file's path, a stream's command or a
  #          websocket's command, as kind says
  # kind     text (sent as UTF-8), binary, file, stream or websocket
  # ctype    the content type, unless a Content-Type header is given
  # error    the message of the error, for a recover
  record Response {
    {status:int 200} {headers:list {}} {body:obj {}} {kind:string text}
    {ctype:string text/plain} {error:string {}}
  }

  # Make a response
  #
  # -text, -html, -json BODY   text, sent as UTF-8, and its content type
  # -binary BYTES              application/octet-stream
  # -file PATH                 the content type from the extension
  # -stream CMD                see the README
  # -body BODY                 the body, the content type unchanged
  # -status N, -headers LIST, -content-type TYPE
  # -cookie {NAME VALUE ?options?}   a Set-Cookie (can repeat)
  # The options can also be written without the dash
  tjit::proc render {args} Response {
    if {[llength $args] % 2} { error "render: an option without a value" }
    set status 200
    set headers {}
    set body {}
    set kind text
    set ctype {}
    set def text/plain
    set err {}
    foreach {k v} $args {
      switch -- [string trimleft $k -] {
        text { set body $v; set def text/plain }
        html { set body $v; set def text/html }
        json { set body $v; set def application/json }
        binary { set body $v; set kind binary; set def application/octet-stream }
        file { set body $v; set kind file; set def {} }
        stream { set body $v; set kind stream }
        body { set body $v }
        status {
          if {![string is integer -strict $v]} { error "render: bad status \"$v\"" }
          set status $v
        }
        headers {
          if {[llength $v] % 2} { error "render: headers must be names and values" }
          lappend headers {*}$v
        }
        content-type { set ctype $v }
        cookie { lappend headers Set-Cookie [format_cookie {*}$v] }
        error { set err $v }
        default { error "render: unknown option \"$k\"" }
      }
    }
    if {$ctype eq ""} { set ctype $def }
    Response new status $status headers $headers body $body kind $kind ctype $ctype error $err
  }

  # A redirect: 302 by default (301, 303, 307, 308)
  proc redirect {url {status 302}} {
    render -status $status -headers [list Location $url]
  }

  # Build a response from a list
  #
  # {200 {body content} text/plain {headers}}
  # {text {body} -headers {} -status {}}
  # {json {body} -headers {} -status {}}
  # {html {body} -headers {} -status {}}
  proc parse_response {response} {
    set n [llength $response]
    set first [lindex $response 0]

    if {$first in {text json html} && $n in {2 4 6}} {
      set opts [list -$first [lindex $response 1]]
      foreach {k v} [lrange $response 2 end] {
        if {$k ni {-headers -status}} { error "invalid response option $k" }
        lappend opts $k $v
      }
      return [render {*}$opts]
    }

    if {[string is integer -strict $first] && $n <= 4} {
      lassign $response status body ctype headers
      return [render -status $status -body $body -content-type $ctype -headers $headers]
    }

    error {invalid response}
  }

  # ---- resp: reading and changing a response

  # get or set a field: with a value, the new response
  proc ResField {field r args} {
    set r [Response from $r]
    if {[llength $args] == 0} { return [dict get $r $field] }
    dict set r $field [lindex $args 0]
    return $r
  }
  proc resp_status {r args} {
    if {[llength $args] && ![string is integer -strict [lindex $args 0]]} {
      error "bad status \"[lindex $args 0]\""
    }
    ResField status $r {*}$args
  }
  proc resp_body {r args} { ResField body $r {*}$args }
  proc resp_ctype {r args} { ResField ctype $r {*}$args }
  proc resp_kind {r} { ResField kind $r }
  proc resp_error {r} { ResField error $r }
  proc resp_headers {r args} {
    if {[llength $args] && [llength [lindex $args 0]] % 2} { error "headers must be names and values" }
    ResField headers $r {*}$args
  }

  # a header (whatever the case of its name), or with a value the
  # response with it set (replaced)
  tjit::proc resp_header {r:Response name args} {
    if {[llength $args] == 0} { return [header_get [dict get $r headers] $name] }
    dict set r headers [header_set [dict get $r headers] $name [lindex $args 0]]
    return $r
  }

  # the response with one more header line, the others kept
  tjit::proc resp_add {r:Response name value} Response {
    set h [dict get $r headers]
    lappend h $name $value
    dict set r headers $h
    return $r
  }

  # the response with a cookie (see format_cookie for the options)
  tjit::proc resp_cookie {r:Response name value args} Response {
    set h [dict get $r headers]
    lappend h Set-Cookie [format_cookie $name $value {*}$args]
    dict set r headers $h
    return $r
  }

  # the response with a token added to a header that is a list (Vary)
  tjit::proc resp_vary {r:Response name token} Response {
    set h [dict get $r headers]
    set old [header_get $h $name]
    foreach t [split $old ,] {
      if {[string equal -nocase [string trim $t] $token]} { return $r }
    }
    dict set r headers [header_set $h $name [expr {$old eq "" ? $token : "$old, $token"}]]
    return $r
  }
}

namespace eval ::tfast {
  namespace ensemble create -command ::tfast::resp -map {
    status ::tfast::http::resp_status
    body ::tfast::http::resp_body
    content-type ::tfast::http::resp_ctype
    kind ::tfast::http::resp_kind
    error ::tfast::http::resp_error
    headers ::tfast::http::resp_headers
    header ::tfast::http::resp_header
    add ::tfast::http::resp_add
    cookie ::tfast::http::resp_cookie
    vary ::tfast::http::resp_vary
  }
}
