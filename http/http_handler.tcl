# http_handler.tcl -- from a request to its response: filters, the route,
# its middlewares and those of its namespaces, recovers and interceptors.
#
# Requests and responses are records (request.tcl, response.tcl): values,
# nothing to destroy after the answer.

package require logger
package require tjit

namespace eval ::tfast::http {

  namespace import ::tfast::router::*

  namespace export \
    dispatch \
    handle_request \
    register_public_path \
    register_public_extension \
    register_filter_proc \
    register_filter_instance \
    on_error \
    print_debug

  variable log [logger::init tfast::http::http_server]
  # {OBJECT HAS_ENTER HAS_LEAVE HAS_RECOVER}
  variable FiltersObjs {}
  # dict: enter, leave, recover -> procs
  variable FiltersProcs {}
  variable PublicPaths {}
  variable PublicExtsEnableds {}

  # Commands called when a request fails (metrics, error reports), before
  # the recovers: cmd request message options (those of catch)
  variable ErrorHooks {}

  # on_error CMD: add a hook; on_error CMD -remove: take it out
  proc on_error {cmd args} {
    variable ErrorHooks
    set ErrorHooks [lsearch -all -inline -not -exact $ErrorHooks $cmd]
    if {"-remove" ni $args} { lappend ErrorHooks $cmd }
    return
  }

  proc run_error_hooks {req err opts} {
    variable ErrorHooks
    variable log
    foreach h $ErrorHooks {
      if {[catch {{*}$h $req $err $opts} e]} { ${log}::warn "error hook $h: $e" }
    }
  }

  proc register_public_path {path} {
    variable PublicPaths
    lappend PublicPaths $path
  }

  proc register_public_extension {exts} {
    variable PublicExtsEnableds
    lappend PublicExtsEnableds $exts
  }

  # @param filter an enter proc, or a dict {enter proc leave proc recover proc}
  proc register_filter_proc {filter} {
    variable FiltersProcs
    if {[llength $filter] == 1} {
      set filter [list enter $filter]
    }
    foreach {type name} $filter {
      if {$type ni {enter leave recover}} {
        return -code error "invalid filter type $type. use enter, leave or recover"
      }
      dict lappend FiltersProcs $type $name
    }
  }

  # @param filter an object with the methods enter, leave or recover
  proc register_filter_instance {filter} {
    variable FiltersObjs
    set ms [info object methods $filter -all]
    lappend FiltersObjs [list $filter [expr {"enter" in $ms}] [expr {"leave" in $ms}] [expr {"recover" in $ms}]]
  }

  tjit::proc is_response {v} { Response is $v }
  tjit::proc is_request {v} { Request is $v }

  # Answer a request
  #
  # @param d dict {method path ?target? ?query? ?headers? ?body? ?bodyfile?
  #   ?remote?}, the names of the headers in lower case and the body in bytes
  # @return {status headers body kind}. kind is text (body is sent as
  #   UTF-8), binary, file (body is its path), stream (body is a command)
  #   or websocket (body is the command that gets the events)
  tjit::proc handle_request {d} {
    variable log
    try {
      return [response_to_list [filter_and_dispatch [new_request $d]]]
    } on error {err opts} {
      # the details are for the log, not for the client
      ${log}::error "$err: [dict get $opts -errorinfo]"
      return [list 500 {Content-Type {text/plain; charset=utf-8}} "Internal Server Error" text]
    }
  }

  # see handle_request
  tjit::proc response_to_list {resp:Response} {
    set kind [dict get $resp kind]
    if {$kind eq "websocket"} {
      return [list 101 {} [dict get $resp body] websocket]
    }
    set status [dict get $resp status]
    set headers [dict get $resp headers]
    set ctype [dict get $resp ctype]
    if {$ctype ne "" && [header_get $headers Content-Type] eq ""} {
      if {$kind ne "binary" && [string match -nocase text/* $ctype]
          && ![string match -nocase *charset=* $ctype]} {
        append ctype "; charset=utf-8"
      }
      lappend headers Content-Type $ctype
    }
    set body [dict get $resp body]
    if {$kind eq "file" && (![file isfile $body] || ![file readable $body])} {
      return [list 404 {Content-Type {text/plain; charset=utf-8}} "Not Found" text]
    }
    list $status $headers $body $kind
  }

  # the answer to an error the client caused (status_error)
  proc status_response {code} {
    render -status $code -text [::tfast::http::server::Reason $code]
  }

  # Filters, the route, recovers, filters again and interceptors
  tjit::proc filter_and_dispatch {request:Request} Response {
    variable log
    variable FiltersObjs
    variable FiltersProcs
    set req $request
    try {
      foreach f $FiltersObjs {
        lassign $f obj enter
        if {!$enter} continue
        set result [$obj enter $req]
        if {[is_response $result]} { return [Response from $result] }
        if {![is_request $result]} { error {wrong filter result} }
        set req [Request from $result]
      }
      foreach p [dict getdef $FiltersProcs enter {}] {
        set result [$p $req]
        if {[is_response $result]} { return [Response from $result] }
        if {![is_request $result]} { error {wrong filter result} }
        set req [Request from $result]
      }
      set response [dispatch $req]
    } on error {err opts} {
      set code [dict get $opts -errorcode]
      if {[lindex $code 0] eq "TFAST" && [lindex $code 1] eq "STATUS"} {
        # the client's fault: its status, no recover
        set response [Response from [status_response [lindex $code 2]]]
      } else {
        ${log}::error "$err: [dict get $opts -errorinfo]"
        run_error_hooks $req $err $opts
        set response [Response from [recover $req $err]]
      }
    }

    # the connection becomes a websocket: there is no answer to change
    if {[dict get $response kind] eq "websocket"} {
      return $response
    }

    foreach f $FiltersObjs {
      lassign $f obj - leave
      if {!$leave} continue
      set result [$obj leave $req $response]
      if {![is_response $result]} { error {wrong filter result} }
      set response [Response from $result]
    }
    foreach p [dict getdef $FiltersProcs leave {}] {
      set result [$p $req $response]
      if {![is_response $result]} { error {wrong filter result} }
      set response [Response from $result]
    }

    set status [dict get $response status]
    if {[has_interceptors $status]} {
      foreach cmd [find_interceptors [path_segments [dict get $req path]] $status] {
        set result [{*}$cmd $req $response]
        if {![is_response $result]} { error {wrong interceptor result} }
        set response [Response from $result]
      }
    }
    return $response
  }

  # The answer to an error: the recovers of the namespaces, else the
  # recover filters, else a 500 that says nothing more
  proc recover {req err} {
    variable FiltersObjs
    variable FiltersProcs
    set fail [render -status 500 -text "Internal Server Error" -error $err]
    set recovers [find_recovers [path_segments [dict get $req path]]]
    if {[llength $recovers]} {
      set response $fail
      foreach cmd $recovers {
        set response [{*}$cmd $req $response]
        if {![is_response $response]} { error {wrong recover result} }
      }
      return $response
    }
    set response {}
    foreach f $FiltersObjs {
      lassign $f obj - - has
      if {!$has} continue
      set response [$obj recover $req $err]
      if {![is_response $response]} { error {wrong recover result} }
    }
    if {$response ne ""} { return $response }
    foreach p [dict getdef $FiltersProcs recover {}] {
      set response [$p $req $err]
      if {![is_response $response]} { error {wrong recover result} }
    }
    if {$response ne ""} { return $response }
    return $fail
  }

  # Run enter middlewares: {1 REQUEST} to go on, or {0 RESPONSE}
  tjit::proc run_enter {cmds request:Request} {
    set req $request
    foreach cmd $cmds {
      set next [{*}$cmd $req]
      if {[is_request $next]} {
        set req [Request from $next]
      } elseif {[is_response $next]} {
        return [list 0 [Response from $next]]
      } else {
        error {wrong enter middleware result}
      }
    }
    list 1 $req
  }

  # The route, its middlewares and those of its namespaces
  tjit::proc dispatch {request:Request} Response {
    set req $request
    set path [dict get $req path]
    set method [dict get $req method]

    if {[string match "/public/*" $path]} {
      return [Response from [dispatch_public $method $path]]
    }

    set psegs [path_segments $path]
    set m [route_match $method $path]

    # GET answers HEAD too (the server leaves the body out), unless a
    # namespace has a middleware for HEAD itself
    if {![llength $m] && $method eq "HEAD" && ![has_ns_middleware $psegs HEAD]} {
      set method GET
      set m [route_match GET $path]
    }

    if {![llength $m]} {
      return [Response from [dispatch_unmatched $req $psegs]]
    }

    set route [::tfast::router::Route from [dict get $m route]]
    dict set req params [dict get $m params]
    dict set req route [dict get $route path]

    # the route's middlewares, then those of its namespaces
    lassign [run_enter [list {*}[dict get $route enter] {*}[find_ns_middlewares enter $psegs $method]] $req] go v
    if {!$go} { return [Response from $v] }
    set req [Request from $v]

    if {[dict get $route ws]} {
      set info [dict create path $path params [dict get $req params] query [dict get $req query] \
                  headers [dict get $req headers] remote [dict get $req remote] ctx [dict get $req ctx]]
      return [Response new status 101 kind websocket \
                body [list ::tfast::http::websocket_event [dict get $route cmd] $info]]
    }

    set result [{*}[dict get $route cmd] $req]
    if {[is_response $result]} {
      set response [Response from $result]
    } else {
      set response [Response from [parse_response $result]]
    }

    foreach cmd [list {*}[dict get $route leave] {*}[find_ns_middlewares leave $psegs $method]] {
      set result [{*}$cmd $req $response]
      if {![is_response $result]} { error {wrong leave middleware result} }
      set response [Response from $result]
    }
    return $response
  }

  # The answer when no route matches the method and the path
  proc dispatch_unmatched {req psegs} {
    set path [dict get $req path]
    set method [dict get $req method]

    # namespace middlewares can answer HEAD and OPTIONS (CORS) by themselves
    if {$method in {HEAD OPTIONS}} {
      lassign [run_enter [find_ns_middlewares enter $psegs $method] $req] go v
      if {!$go} { return $v }
      set req $v
    }

    set allow [find_methods $path]
    if {[llength $allow] == 0} {
      return [not_found]
    }
    if {"GET" in $allow} {
      lappend allow HEAD
    }
    lappend allow OPTIONS
    set allow [join [lsort -unique $allow] ", "]
    if {$method eq "OPTIONS"} {
      return [render -status 204 -headers [list Allow $allow]]
    }
    render -status 405 -text "Method Not Allowed" -headers [list Allow $allow]
  }

  proc not_found {} {
    render -status 404 -text "Not Found"
  }

  # Find a file below /public
  #
  # Dotfiles and paths that lead out of the public directory (.., symbolic
  # links) are not found.
  proc dispatch_public {method path} {
    variable PublicPaths
    variable PublicExtsEnableds

    if {$method ni {GET HEAD}} {
      return [render -status 405 -text "Method Not Allowed" -headers {Allow {GET, HEAD}}]
    }

    set parts [lrange [split $path /] 2 end]
    foreach part $parts {
      if {[string index $part 0] eq "." || [regexp {[\\\x00]|%2F} $part]} {
        return [not_found]
      }
    }

    foreach public_path $PublicPaths {
      # (file normalize follows every link but the last: hence __)
      set root [file dirname [file normalize [file join $public_path __]]]
      set file [file join $root {*}[lmap part $parts {
        if {$part eq ""} continue
        # ~ and drive letters are names here, not roots
        string cat ./ $part
      }]]

      if {[file isdirectory $file]} {
        if {![file isfile [file join $file index.html]]} continue
        if {[lindex $parts end] ne ""} {
          set encoded [lmap part $parts { urlencode $part }]
          return [render -status 301 -headers [list Location /public/[join $encoded /]/]]
        }
        set file [file join $file index.html]
      }

      if {![file isfile $file] || ![file readable $file]} continue

      set real [file dirname [file normalize [file join $file __]]]
      if {[string first [string trimright $root /]/ $real] != 0} continue

      if {[llength $PublicExtsEnableds] > 0 && "*" ni $PublicExtsEnableds
          && [file extension $file] ni $PublicExtsEnableds} {
        continue
      }

      return [render -file $real]
    }

    not_found
  }

  # Deliver an event of a websocket to the handler of its route
  # @param info dict {path params query headers remote ctx}, the data of open
  proc websocket_event {cmd info event sock data} {
    if {$event eq "open"} {
      set data $info
    }
    {*}$cmd $event $sock $data
  }

  proc print_debug {} {
    variable PublicPaths
    variable PublicExtsEnableds
    variable FiltersObjs
    variable FiltersProcs

    puts "::> public -> $PublicPaths, exts: $PublicExtsEnableds"
    puts "::> filters proc -> $FiltersProcs"
    puts "::> filters objects -> $FiltersObjs"
    puts "::>"
  }
}
