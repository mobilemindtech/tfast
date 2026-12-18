# request.tcl -- the request: a typed record (tjit::data::record), and the
# `req` ensemble that reads it.
#
# A request is a value, a dict of fixed fields: a handler reads it with
# `req params $req id` or, where speed matters, with `dict get $req params
# id`. A middleware that changes it returns the new value (`req set $req
# user bob`, or `dict set req ...`).

package require tjit

namespace eval ::tfast::http {

  namespace import ::tjit::data::record
  namespace export Request new_request decode_body status_error

  # the largest body that form, multipart and JSON parse (bytes): set by
  # serve -maxform. Bodies up to -maxbody can still be read as they are
  variable MAXFORM 8388608
  # the most fields of a query or a form (a dict with many keys is slow to
  # build, and Tcl's hash of strings has no random seed)
  variable MAXFIELDS 1000

  # method    GET, POST... in upper case
  # path      decoded, with "." and ".." resolved (an encoded / is %2F)
  # target    as it came in the request line
  # query     dict
  # params    dict, the parameters of the route
  # headers   dict, the names in lower case
  # ctype     the content type (text/plain without one)
  # body      the body: text for text, JSON, XML and forms; else bytes
  # raw       the body as bytes
  # bodyfile  the file that holds a large body (then body and raw are "")
  # remote    the address of the client
  # route     the path of the route that answers (/user/:id)
  # ctx       dict, free for middlewares and handlers (req set, req get)
  record Request {
    method:string path:string {target:string {}} {query:dict {}} {params:dict {}}
    {headers:dict {}} {ctype:string text/plain} {body:obj {}} {raw:obj {}}
    {bodyfile:string {}} {remote:string {}} {route:string {}} {ctx:dict {}}
  }

  # A request from a dict {method path ?target? ?query? ?headers? ?body?
  # ?bodyfile? ?remote?}: the body in bytes, the names of the headers in
  # lower case
  tjit::proc new_request {d} Request {
    set headers [dict getdef $d headers {}]
    set ctype [dict getdef $headers content-type {}]
    if {$ctype eq ""} { set ctype text/plain }
    set raw [dict getdef $d body {}]
    set path [dict get $d path]
    Request new method [string toupper [dict get $d method]] path $path \
      target [dict getdef $d target $path] query [dict getdef $d query {}] \
      headers $headers ctype $ctype body [decode_body $ctype $raw] raw $raw \
      bodyfile [dict getdef $d bodyfile {}] remote [dict getdef $d remote {}]
  }

  # The text of a body whose content type is text, or the same bytes
  tjit::proc decode_body {content_type data} {
    if {$data eq ""} { return "" }
    if {[regexp -nocase {^(text/|application/(json|javascript|xml|x-www-form-urlencoded|[^;]*\+(json|xml)))} $content_type]} {
      return [encoding convertfrom -profile replace utf-8 $data]
    }
    return $data
  }

  # An error that the client caused: the answer is that status (413, 400,
  # 415...), not a 500, and the recovers are not called
  proc status_error {code {msg ""}} {
    if {$msg eq ""} { set msg "status $code" }
    return -code error -level 1 -errorcode [list TFAST STATUS $code] $msg
  }

  # ---- req: reading a request

  # @param args ?name? ?default?
  tjit::proc Lookup {d args} {
    if {[llength $args] == 0} { return $d }
    dict getdef $d [lindex $args 0] [lindex $args 1]
  }

  tjit::proc req_method {r:Request} { dict get $r method }
  tjit::proc req_path {r:Request} { dict get $r path }
  tjit::proc req_target {r:Request} { dict get $r target }
  tjit::proc req_remote {r:Request} { dict get $r remote }
  tjit::proc req_route {r:Request} { dict get $r route }
  tjit::proc req_ctype {r:Request} { dict get $r ctype }
  tjit::proc req_bodyfile {r:Request} { dict get $r bodyfile }
  tjit::proc req_headers {r:Request} { dict get $r headers }

  tjit::proc req_is {r:Request verb} {
    expr {[string equal -nocase [dict get $r method] $verb]}
  }

  tjit::proc req_params {r:Request args} { Lookup [dict get $r params] {*}$args }
  tjit::proc req_query {r:Request args} { Lookup [dict get $r query] {*}$args }

  # a header, whatever the case of its name
  tjit::proc req_header {r:Request name} {
    dict getdef [dict get $r headers] [string tolower $name] {}
  }

  tjit::proc req_cookies {r:Request args} {
    Lookup [parse_cookies [dict getdef [dict get $r headers] cookie {}]] {*}$args
  }

  # the body: text when the content type is (read from its file if large)
  proc req_body {r} {
    set r [Request from $r]
    if {[dict get $r bodyfile] ne "" && [dict get $r body] eq ""} {
      return [decode_body [dict get $r ctype] [req_raw $r]]
    }
    dict get $r body
  }

  # the body as it came, bytes
  proc req_raw {r} {
    set r [Request from $r]
    set f [dict get $r bodyfile]
    if {$f eq "" || [dict get $r raw] ne ""} { return [dict get $r raw] }
    set ch [open $f rb]
    try { read $ch } finally { close $ch }
  }

  # the size of the body, in bytes
  proc body_size {r} {
    set f [dict get $r bodyfile]
    if {$f ne "" && [dict get $r raw] eq ""} { return [file size $f] }
    string length [dict get $r raw]
  }

  # the body as bytes, for a parse: 413 above -maxform
  proc form_bytes {r} {
    variable MAXFORM
    set r [Request from $r]
    if {[body_size $r] > $MAXFORM} { status_error 413 "body larger than -maxform" }
    req_raw $r
  }

  # The fields of a form, urlencoded or multipart (the parts without a
  # file), a dict, or one of them. Read from ctx when form_body did it
  proc req_form {r args} {
    set r [Request from $r]
    set ctx [dict get $r ctx]
    if {[dict exists $ctx form]} { return [Lookup [dict get $ctx form] {*}$args] }
    Lookup [lindex [parse_form $r] 0] {*}$args
  }

  # The files of a multipart form: a list of dicts {name filename type data}
  proc req_files {r} {
    set r [Request from $r]
    set ctx [dict get $r ctx]
    if {[dict exists $ctx files]} { return [dict get $ctx files] }
    lindex [parse_form $r] 1
  }

  # {fields files} of the body: fields a dict, files a list
  proc parse_form {r} {
    variable MAXFIELDS
    set ct [dict get $r ctype]
    if {[string match -nocase application/x-www-form-urlencoded* $ct]} {
      return [list [parse_query [form_bytes $r] $MAXFIELDS] {}]
    }
    if {[string match -nocase multipart/form-data* $ct]} {
      set fields {}
      set files {}
      foreach part [parse_multipart $ct [form_bytes $r]] {
        if {[dict get $part filename] eq ""} {
          dict set fields [dict get $part name] [encoding convertfrom -profile replace utf-8 [dict get $part data]]
        } else {
          lappend files $part
        }
      }
      return [list $fields $files]
    }
    list {} {}
  }

  # The parts of a multipart/form-data body
  # @return list of dicts {name N filename F type T data BYTES}
  proc req_multipart {r} {
    set r [Request from $r]
    parse_multipart [dict get $r ctype] [form_bytes $r]
  }

  # One parameter: of the route, else of the form, else of the query
  proc req_param {r name {default {}}} {
    set r [Request from $r]
    if {[dict exists [dict get $r params] $name]} { return [dict get $r params $name] }
    set form [req_form $r]
    if {[dict exists $form $name]} { return [dict get $form $name] }
    dict getdef [dict get $r query] $name $default
  }

  # The body parsed as JSON (a dict or a list): from ctx when json_body did
  # it. 400 when it is not JSON
  proc req_json {r} {
    set r [Request from $r]
    set ctx [dict get $r ctx]
    if {[dict exists $ctx json]} { return [dict get $ctx json] }
    parse_json [form_bytes $r]
  }

  proc parse_json {bytes} {
    package require json
    set text [encoding convertfrom -profile replace utf-8 $bytes]
    if {[string trim $text] eq ""} { status_error 400 "empty JSON body" }
    # json2dict alone takes {x} and trailing garbage
    if {![::json::validate $text] || [catch {::json::json2dict $text} v]} {
      status_error 400 "bad JSON"
    }
    return $v
  }

  # A value of ctx, for middlewares and handlers
  tjit::proc req_get {r:Request key {default {}}} {
    dict getdef [dict get $r ctx] $key $default
  }

  # The request with a value in ctx
  tjit::proc req_set {r:Request key value} Request {
    set ctx [dict get $r ctx]
    dict set ctx $key $value
    dict set r ctx $ctx
    return $r
  }
}

namespace eval ::tfast {
  namespace ensemble create -command ::tfast::req -map {
    method ::tfast::http::req_method
    path ::tfast::http::req_path
    target ::tfast::http::req_target
    remote ::tfast::http::req_remote
    route ::tfast::http::req_route
    content-type ::tfast::http::req_ctype
    bodyfile ::tfast::http::req_bodyfile
    headers ::tfast::http::req_headers
    header ::tfast::http::req_header
    is ::tfast::http::req_is
    params ::tfast::http::req_params
    query ::tfast::http::req_query
    cookies ::tfast::http::req_cookies
    body ::tfast::http::req_body
    raw ::tfast::http::req_raw
    form ::tfast::http::req_form
    files ::tfast::http::req_files
    multipart ::tfast::http::req_multipart
    param ::tfast::http::req_param
    json ::tfast::http::req_json
    get ::tfast::http::req_get
    set ::tfast::http::req_set
  }
}
