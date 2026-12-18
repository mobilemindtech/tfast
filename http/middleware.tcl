# middleware.tcl -- ready-made middlewares.
#
# Each command returns a middleware: a dict {enter HANDLER ?leave HANDLER?}
# that `tfast use PATH ...` registers for a namespace, or that a route takes
# among its handlers (`tfast post /x [json_body] {req {...}}`).
#
#   cors              CORS: preflight and the headers of the answers
#   json_body         the body parsed as JSON, in ctx json
#   form_body         a urlencoded or multipart form, in ctx form and files
#   basic_auth        HTTP Basic authentication, the user in ctx user
#   bearer_auth       a bearer token, its user in ctx user
#   security_headers  X-Frame-Options, Referrer-Policy, HSTS, CSP...
#   request_id        X-Request-Id, in ctx request_id and in the answer
#   body_limit        413 above a size, for a route or a namespace
#   rate_limit        429 above a number of requests per period (per IP)
#   origin_check      403 to cross-site writes and websockets (CSRF, CSWSH)
#   etag              an ETag for text answers: 304 when the client has it

namespace eval ::tfast::middleware {

  namespace export cors json_body form_body basic_auth bearer_auth \
    security_headers request_id body_limit rate_limit origin_check etag

  # an enter handler that calls cmd with the request and opts
  proc Enter {cmd opts} {
    list req "[list ::tfast::middleware::$cmd $opts] \$req"
  }
  proc Leave {cmd opts} {
    list {req resp} "[list ::tfast::middleware::$cmd $opts] \$req \$resp"
  }

  # options in a dict, the names without the dash; unknown ones refused
  proc Options {name args known} {
    if {[llength $args] % 2} { return -code error -level 2 "$name: an option without a value" }
    set opts {}
    foreach {k v} $args {
      set k [string trimleft $k -]
      if {![dict exists $known $k]} {
        return -code error -level 2 "$name: unknown option \"$k\": must be [join [dict keys $known] {, }]"
      }
      dict set opts $k $v
    }
    dict merge $known $opts
  }

  # a short answer, its reason as the body
  proc Status {code args} {
    ::tfast::http::render -status $code -text [::tfast::http::server::Reason $code] {*}$args
  }

  # the same strings, in a time that does not tell where they differ
  proc SecureEq {a b} {
    binary scan [encoding convertto utf-8 $a] cu* la
    binary scan [encoding convertto utf-8 $b] cu* lb
    set diff [expr {[llength $la] != [llength $lb]}]
    foreach x $la y $lb {
      if {$x eq ""} { set x 0 }
      if {$y eq ""} { set y 0 }
      set diff [expr {$diff | ($x ^ $y)}]
    }
    expr {$diff == 0}
  }

  # ---- cors

  # cors ?origin LIST? ?methods M? ?headers H? ?expose H? ?credentials BOOL?
  #   ?max-age S?
  #
  # origin: * (the default) or a list of origins (https://app.example);
  # the Origin of the request is sent back when it is in the list.
  # credentials needs the list: with *, any site could read the answers
  # with the user's cookies.
  # A preflight (OPTIONS with Access-Control-Request-Method) is answered
  # here, with 204; the other answers get the headers on the way out
  proc cors {args} {
    set o [Options cors $args {
      origin * methods {GET, HEAD, POST, PUT, PATCH, DELETE} headers {} expose {}
      credentials 0 max-age 600
    }]
    if {[dict get $o origin] eq "*" && [string is true -strict [dict get $o credentials]]} {
      return -code error "cors: credentials needs a list of origins, not *"
    }
    dict create enter [Enter CorsEnter $o] leave [Leave CorsLeave $o]
  }

  # the Access-Control-Allow-Origin for a request, "" if it is not allowed
  proc CorsOrigin {o req} {
    set origin [::tfast::http::req_header $req Origin]
    set allowed [dict get $o origin]
    if {$allowed eq "*"} { return * }
    if {$origin ne "" && $origin in $allowed} { return $origin }
    return ""
  }

  proc CorsHeaders {o req resp} {
    set allow [CorsOrigin $o $req]
    if {[dict get $o origin] ne "*"} {
      set resp [::tfast::http::resp_vary $resp Vary Origin]
    }
    if {$allow eq ""} { return $resp }
    set resp [::tfast::http::resp_header $resp Access-Control-Allow-Origin $allow]
    if {[dict get $o credentials]} {
      set resp [::tfast::http::resp_header $resp Access-Control-Allow-Credentials true]
    }
    return $resp
  }

  proc CorsEnter {o req} {
    if {[dict get $req method] ne "OPTIONS"
        || [::tfast::http::req_header $req Access-Control-Request-Method] eq ""} {
      return $req
    }
    set resp [CorsHeaders $o $req [::tfast::http::render -status 204]]
    if {[CorsOrigin $o $req] eq ""} { return $resp }
    set resp [::tfast::http::resp_header $resp Access-Control-Allow-Methods [dict get $o methods]]
    set h [dict get $o headers]
    if {$h eq ""} {
      # the headers the browser asks for
      set h [::tfast::http::req_header $req Access-Control-Request-Headers]
    }
    if {$h ne ""} {
      set resp [::tfast::http::resp_header $resp Access-Control-Allow-Headers $h]
      set resp [::tfast::http::resp_vary $resp Vary Access-Control-Request-Headers]
    }
    if {[dict get $o max-age] ne ""} {
      set resp [::tfast::http::resp_header $resp Access-Control-Max-Age [dict get $o max-age]]
    }
    return $resp
  }

  proc CorsLeave {o req resp} {
    set resp [CorsHeaders $o $req $resp]
    if {[dict get $o expose] ne "" && [CorsOrigin $o $req] ne ""} {
      set resp [::tfast::http::resp_header $resp Access-Control-Expose-Headers [dict get $o expose]]
    }
    return $resp
  }

  # ---- json_body

  # json_body ?required BOOL? ?max BYTES?
  #
  # A JSON body (application/json, +json) parsed into ctx json (a dict or
  # a list, from tcllib's json): 400 when it is not JSON. required: 415 for
  # a POST, PUT or PATCH that is not JSON. max: 413 above it (the default
  # is serve -maxform)
  proc json_body {args} {
    dict create enter [Enter JsonEnter [Options json_body $args {required 0 max {}}]]
  }

  proc JsonEnter {o req} {
    set ct [dict get $req ctype]
    set isjson [regexp -nocase {^application/([^;]*\+)?json\s*(;|$)} $ct]
    if {!$isjson} {
      if {[dict get $o required] && [dict get $req method] in {POST PUT PATCH}} {
        return [Status 415]
      }
      return $req
    }
    if {[::tfast::http::body_size $req] == 0} { return $req }
    LimitCheck $o $req
    ::tfast::http::req_set $req json [::tfast::http::parse_json [::tfast::http::form_bytes $req]]
  }

  proc LimitCheck {o req} {
    set max [dict get $o max]
    if {$max ne "" && [::tfast::http::body_size $req] > $max} {
      ::tfast::http::status_error 413 "body larger than $max"
    }
  }

  # ---- form_body

  # form_body ?max BYTES?
  #
  # A urlencoded or multipart/form-data body parsed into ctx form (a dict
  # of the fields) and files (a list of dicts {name filename type data});
  # `req form` and `req files` then read them. 413 above max (the default
  # is serve -maxform) or with more than 1000 fields
  proc form_body {args} {
    dict create enter [Enter FormEnter [Options form_body $args {max {}}]]
  }

  proc FormEnter {o req} {
    set ct [dict get $req ctype]
    if {![regexp -nocase {^(application/x-www-form-urlencoded|multipart/form-data)} $ct]} {
      return $req
    }
    LimitCheck $o $req
    lassign [::tfast::http::parse_form $req] fields files
    set req [::tfast::http::req_set $req form $fields]
    ::tfast::http::req_set $req files $files
  }

  # ---- basic_auth

  # basic_auth ?users {USER PASSWORD ...}? ?check CMD? ?realm R?
  #
  # 401 with WWW-Authenticate without a valid Authorization: Basic. check:
  # a command called with the user and the password, true to accept. The
  # user goes to ctx user. Send it only over TLS (a proxy in front)
  proc basic_auth {args} {
    set o [Options basic_auth $args {users {} check {} realm restricted}]
    if {[dict get $o check] eq "" && ![dict size [dict get $o users]]} {
      return -code error "basic_auth: users or check is needed"
    }
    dict create enter [Enter BasicEnter $o]
  }

  proc BasicEnter {o req} {
    set realm [string map {\" ""} [dict get $o realm]]
    set deny [Status 401 -headers [list WWW-Authenticate "Basic realm=\"$realm\", charset=\"UTF-8\""]]
    set auth [::tfast::http::req_header $req Authorization]
    if {![regexp -nocase {^Basic\s+([A-Za-z0-9+/=]+)\s*$} $auth -> b64]} { return $deny }
    if {[catch {encoding convertfrom -profile strict utf-8 [binary decode base64 -strict $b64]} pair]} {
      return $deny
    }
    set i [string first : $pair]
    if {$i < 0} { return $deny }
    set user [string range $pair 0 $i-1]
    set pass [string range $pair $i+1 end]
    set check [dict get $o check]
    if {$check ne ""} {
      set ok [{*}$check $user $pass]
    } else {
      set users [dict get $o users]
      set ok [expr {[SecureEq $pass [dict getdef $users $user \x00]] && [dict exists $users $user]}]
    }
    if {![string is true -strict $ok]} { return $deny }
    ::tfast::http::req_set $req user $user
  }

  # ---- bearer_auth

  # bearer_auth ?tokens {TOKEN USER ...}? ?check CMD? ?realm R?
  #
  # 401 with WWW-Authenticate without a valid Authorization: Bearer. check:
  # a command called with the token that returns its user, "" to refuse
  # (a JWT, a session in a database). The user goes to ctx user and the
  # token to ctx token
  proc bearer_auth {args} {
    set o [Options bearer_auth $args {tokens {} check {} realm api}]
    if {[dict get $o check] eq "" && ![dict size [dict get $o tokens]]} {
      return -code error "bearer_auth: tokens or check is needed"
    }
    dict create enter [Enter BearerEnter $o]
  }

  proc BearerEnter {o req} {
    set realm [string map {\" ""} [dict get $o realm]]
    set auth [::tfast::http::req_header $req Authorization]
    if {![regexp -nocase {^Bearer\s+([A-Za-z0-9._~+/-]+=*)\s*$} $auth -> token]} {
      return [Status 401 -headers [list WWW-Authenticate "Bearer realm=\"$realm\""]]
    }
    set check [dict get $o check]
    set user ""
    if {$check ne ""} {
      set user [{*}$check $token]
    } else {
      dict for {t u} [dict get $o tokens] {
        if {[SecureEq $token $t]} { set user $u }
      }
    }
    if {$user eq ""} {
      return [Status 401 -headers [list WWW-Authenticate "Bearer realm=\"$realm\", error=\"invalid_token\""]]
    }
    set req [::tfast::http::req_set $req user $user]
    ::tfast::http::req_set $req token $token
  }

  # ---- security_headers

  # security_headers ?frame DENY|SAMEORIGIN|""? ?referrer POLICY? ?hsts SECONDS?
  #   ?csp POLICY? ?coop POLICY? ?nosniff BOOL?
  #
  # Headers that browsers obey, on every answer that does not set them.
  # hsts (0, off by default) only behind TLS
  proc security_headers {args} {
    set o [Options security_headers $args {
      frame DENY referrer strict-origin-when-cross-origin hsts 0 csp {} coop same-origin
      nosniff 1
    }]
    set h {}
    # the browser keeps to the Content-Type: an upload is not run as HTML
    if {[string is true -strict [dict get $o nosniff]]} { lappend h X-Content-Type-Options nosniff }
    if {[dict get $o frame] ne ""} { lappend h X-Frame-Options [dict get $o frame] }
    if {[dict get $o referrer] ne ""} { lappend h Referrer-Policy [dict get $o referrer] }
    if {[dict get $o hsts] > 0} { lappend h Strict-Transport-Security "max-age=[dict get $o hsts]; includeSubDomains" }
    if {[dict get $o csp] ne ""} { lappend h Content-Security-Policy [dict get $o csp] }
    if {[dict get $o coop] ne ""} { lappend h Cross-Origin-Opener-Policy [dict get $o coop] }
    dict create leave [Leave SecurityLeave $h]
  }

  proc SecurityLeave {h req resp} {
    set have [dict get $resp headers]
    foreach {k v} $h {
      if {[::tfast::http::header_get $have $k] eq ""} {
        set resp [::tfast::http::resp_add $resp $k $v]
      }
    }
    return $resp
  }

  # ---- request_id

  # request_id ?header NAME?
  #
  # The id the client (or a proxy) sent, if it is short and plain, else a
  # new one: in ctx request_id and in the answer
  proc request_id {args} {
    set o [Options request_id $args {header X-Request-Id}]
    dict create enter [Enter IdEnter $o] leave [Leave IdLeave $o]
  }

  variable IdSeq 0
  proc IdEnter {o req} {
    variable IdSeq
    set id [::tfast::http::req_header $req [dict get $o header]]
    if {![regexp {^[A-Za-z0-9._:-]{1,128}$} $id]} {
      set id [format %08x%04x%04x%08x [clock seconds] [expr {[pid] & 0xffff}] \
                [expr {[incr IdSeq] & 0xffff}] [expr {int(rand() * 0xffffffff)}]]
    }
    ::tfast::http::req_set $req request_id $id
  }

  proc IdLeave {o req resp} {
    ::tfast::http::resp_header $resp [dict get $o header] [::tfast::http::req_get $req request_id]
  }

  # ---- body_limit

  # body_limit MAX: 413 when the body is larger than MAX bytes
  proc body_limit {max} {
    if {![string is integer -strict $max] || $max < 0} {
      return -code error "body_limit: expected a size in bytes but got \"$max\""
    }
    dict create enter [Enter LimitEnter [dict create max $max]]
  }

  proc LimitEnter {o req} {
    if {[::tfast::http::body_size $req] > [dict get $o max]} { return [Status 413] }
    return $req
  }

  # ---- rate_limit

  # rate_limit ?limit N? ?per SECONDS? ?key CMD? ?name NAME?
  #
  # At most N requests per period (a fixed window) for each client: 429
  # with Retry-After above it. The count is shared by the workers. key: a
  # command called with the request that returns what is counted (by
  # default the address of the client: behind a proxy, read its header)
  proc rate_limit {args} {
    variable RateSeq
    set o [Options rate_limit $args {limit 100 per 60 key {} name {}}]
    foreach k {limit per} {
      if {![string is integer -strict [dict get $o $k]] || [dict get $o $k] < 1} {
        return -code error "rate_limit: $k must be a positive integer"
      }
    }
    if {[dict get $o name] eq ""} { dict set o name rl[incr RateSeq] }
    package require Thread
    dict create enter [Enter RateEnter $o]
  }
  variable RateSeq 0

  proc RateEnter {o req} {
    set key [dict get $o key]
    set who [expr {$key eq "" ? [dict get $req remote] : [{*}$key $req]}]
    set per [dict get $o per]
    set now [clock seconds]
    set win [expr {$now / $per}]
    set ary tfast_rl_[dict get $o name]
    set n [tsv::lock $ary {
      # a new window: the counts of the last one go
      if {![tsv::exists $ary ""] || [tsv::get $ary ""] != $win} {
        catch {tsv::unset $ary}
        tsv::set $ary "" $win
      }
      tsv::incr $ary c,$who
    }]
    if {$n > [dict get $o limit]} {
      return [Status 429 -headers [list Retry-After [expr {($win + 1) * $per - $now}]]]
    }
    return $req
  }

  # ---- origin_check

  # origin_check ?origins LIST?
  #
  # 403 to a POST, PUT, PATCH or DELETE, or to the opening of a websocket,
  # that comes from another site: Origin not in origins (by default the
  # origin of the Host the request names), or Sec-Fetch-Site cross-site.
  # Requests without either (not from a browser) pass
  proc origin_check {args} {
    dict create enter [Enter OriginEnter [Options origin_check $args {origins {}}]]
  }

  proc OriginEnter {o req} {
    set method [dict get $req method]
    set ws [expr {$method eq "GET" && [string equal -nocase [::tfast::http::req_header $req Upgrade] websocket]}]
    if {$method ni {POST PUT PATCH DELETE} && !$ws} { return $req }
    set origin [::tfast::http::req_header $req Origin]
    if {$origin ne "" && $origin ne "null"} {
      set allowed [dict get $o origins]
      if {![llength $allowed]} {
        set host [::tfast::http::req_header $req Host]
        set allowed [list http://$host https://$host]
      }
      if {$origin in $allowed} { return $req }
      return [Status 403]
    }
    if {$origin eq "null" || [::tfast::http::req_header $req Sec-Fetch-Site] eq "cross-site"} {
      return [Status 403]
    }
    return $req
  }

  # ---- etag

  # etag: a weak ETag (CRC-32 and size) for text and binary answers with
  # status 200 that have none: the server answers 304 to If-None-Match
  proc etag {} {
    dict create leave [Leave EtagLeave {}]
  }

  proc EtagLeave {o req resp} {
    if {[dict get $resp status] != 200 || [dict get $resp kind] ni {text binary}
        || [::tfast::http::header_get [dict get $resp headers] ETag] ne ""} {
      return $resp
    }
    set body [dict get $resp body]
    if {[dict get $resp kind] eq "text"} { set body [encoding convertto utf-8 $body] }
    ::tfast::http::resp_add $resp ETag [format {W/"%08x-%x"} [zlib crc32 $body] [string length $body]]
  }
}
