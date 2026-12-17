package require logger
package require tools

namespace import ::tools::dicts::*
namespace import ::tfast::router::*

namespace eval ::tfast::http {

  namespace export \
  add_controller \
  dispatch \
  handle_request \
  register_public_path \
  register_public_extension \
  register_filter_proc \
  register_filter_instance \
  print_debug

  variable Controllers
  variable FiltersObjs
  variable FiltersProcs
  variable PublicPaths
  variable PublicExtsEnableds
  variable Tracking
  variable Tracked
  variable log

  set log [logger::init tfast::http::http_server]

  set Controllers {}
  set FiltersObjs {}
  set FiltersProcs {}
  set PublicPaths {}
  set PublicExtsEnableds {}
  # the requests and responses created while a request is answered,
  # destroyed after it
  set Tracking false
  set Tracked {}

  # register public path
  proc register_public_path {path} {
    variable PublicPaths
    lappend PublicPaths $path
  }

  # register filter by proc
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

  # register filter by object
  proc register_filter_instance {filter} {
    variable FiltersObjs
    lappend FiltersObjs $filter
  }

  # configure extensions enabled on public path
  proc register_public_extension {exts} {
    variable PublicExtsEnableds
    lappend PublicExtsEnableds $exts
  }

  # add controller instance on cache
  proc add_controller {ctrl} {
    variable Controllers
    dict set Controllers [info object class $ctrl] $ctrl
  }

  # remember an object created while a request is answered
  proc track {obj} {
    variable Tracking
    variable Tracked
    if {$Tracking} {
      lappend Tracked $obj
    }
  }

  # Answer a request
  #
  # @param req dict {method path query headers body bodyfile remote}, the
  #   names of the headers in lower case and the body in bytes
  # @return {status headers body kind}. kind is text (body is sent as
  #   UTF-8), binary, file (body is its path), stream (body is a command)
  #   or websocket (body is the command that gets the events)
  proc handle_request {req} {
    variable log
    variable Tracking
    variable Tracked

    set saved [list $Tracking $Tracked]
    set Tracking true
    set Tracked {}

    try {
      set headers [dicts get $req headers {}]
      set ctype [header_get $headers content-type]
      if {$ctype eq ""} {
        set ctype text/plain
      }
      set bytes [dicts get $req body {}]

      set request [Request new \
                     method [dict get $req method] \
                     path [dict get $req path] \
                     target [dicts get $req target {}] \
                     query [dicts get $req query {}] \
                     headers $headers \
                     content-type $ctype \
                     body [decode_body $ctype $bytes] \
                     raw-body $bytes \
                     bodyfile [dicts get $req bodyfile {}] \
                     remote [dicts get $req remote {}]]

      return [response_to_list [filter_and_dispatch $request]]

    } on error {err opts} {
      # the details are for the log, not for the client
      ${log}::error "$err: [dict get $opts -errorinfo]"
      return [list 500 {Content-Type {text/plain; charset=utf-8}} "Internal Server Error" text]

    } finally {
      foreach obj $Tracked {
        if {[info object isa object $obj]} {
          $obj destroy
        }
      }
      lassign $saved Tracking Tracked
    }
  }

  # see handle_request
  proc response_to_list {response} {
    set status [$response status]
    set headers [$response headers]

    if {[$response bool websocket]} {
      return [list 101 {} [$response prop ws-handler] websocket]
    }

    set ctype [$response content-type]
    if {$ctype ne "" && [$response header Content-Type] eq ""} {
      if {[string match -nocase text/* $ctype] && ![string match -nocase *charset=* $ctype]
          && ![$response bool binary]} {
        append ctype "; charset=utf-8"
      }
      lappend headers Content-Type $ctype
    }

    if {[$response present file]} {
      set file [$response prop file]
      if {![file isfile $file] || ![file readable $file]} {
        return [list 404 {Content-Type {text/plain; charset=utf-8}} "Not Found" text]
      }
      return [list $status $headers $file file]
    }

    if {[$response present stream]} {
      return [list $status $headers [$response prop stream] stream]
    }

    list $status $headers [$response body] [expr {[$response bool binary] ? "binary" : "text"}]
  }

  proc is_response {result} {
    expr {[info object isa object $result] && [info object class $result ::tfast::http::Response]}
  }

  proc is_request {result} {
    expr {[info object isa object $result] && [info object class $result ::tfast::http::Request]}
  }

  # Call a middleware, an interceptor or a route action
  # @param code_type proc or lambda
  proc call_handler {code_type code args} {
    switch -- $code_type {
      proc { uplevel #0 [list $code {*}$args] }
      lambda { uplevel #0 [list apply $code {*}$args] }
      default { return -code error "unknown handler type $code_type" }
    }
  }

  proc apply_object_filter_enter {request} {
    variable FiltersObjs
    foreach filter $FiltersObjs {
      if {"enter" in [info object methods $filter -all]} {
        set result [$filter enter $request]
        if {[is_response $result]} {
          return $result
        } elseif {[is_request $result]} {
          set request $result
        } else {
          return -code error {wrong filter result}
        }
      }
    }
    return $request
  }

  proc apply_proc_filter_enter {request} {
    variable FiltersProcs
    foreach enter [dicts get $FiltersProcs enter {}] {
      set result [uplevel #0 [list $enter $request]]
      if {[is_response $result]} {
        return $result
      } elseif {[is_request $result]} {
        set request $result
      } else {
        return -code error {wrong filter result}
      }
    }
    return $request
  }

  proc apply_object_filter_leave {request response} {
    variable FiltersObjs
    foreach filter $FiltersObjs {
      if {"leave" in [info object methods $filter -all]} {
        set response [$filter leave $request $response]
        if {![is_response $response]} {
          return -code error {wrong filter result}
        }
      }
    }
    return $response
  }

  proc apply_proc_filter_leave {request response} {
    variable FiltersProcs
    foreach leave [dicts get $FiltersProcs leave {}] {
      set response [uplevel #0 [list $leave $request $response]]
      if {![is_response $response]} {
        return -code error {wrong filter result}
      }
    }
    return $response
  }

  # @return a response, or an empty string without a recover filter
  proc apply_object_filter_recover {request err} {
    variable FiltersObjs
    set response {}
    foreach filter $FiltersObjs {
      if {"recover" in [info object methods $filter -all]} {
        set response [$filter recover $request $err]
        if {![is_response $response]} {
          return -code error {wrong recover result}
        }
      }
    }
    return $response
  }

  # @return a response, or an empty string without a recover filter
  proc apply_proc_filter_recover {request err} {
    variable FiltersProcs
    set response {}
    foreach recover [dicts get $FiltersProcs recover {}] {
      set response [uplevel #0 [list $recover $request $err]]
      if {![is_response $response]} {
        return -code error {wrong recover result}
      }
    }
    return $response
  }

  # @param response the 500 answer, with the message on the prop error
  # @return a response, or an empty string without a recover interceptor
  proc apply_route_recovers {request response} {
    set recovers [find_recovers [$request prop path]]
    if {[llength $recovers] == 0} {
      return {}
    }
    foreach recover $recovers {
      set response [call_handler {*}$recover $request $response]
      if {![is_response $response]} {
        return -code error {wrong recover result}
      }
    }
    return $response
  }

  proc apply_route_interceptors {request response} {
    set status [$response prop status]
    set interceptors [find_interceptors [$request prop path] $status]
    foreach interceptor [dicts get $interceptors $status {}] {
      set response [call_handler {*}$interceptor $request $response]
      if {![is_response $response]} {
        return -code error {wrong interceptor result}
      }
    }
    return $response
  }

  proc filter_and_dispatch {request} {

    variable log

    try {
      set result [apply_object_filter_enter $request]

      if {[is_request $result]} {
        set result [apply_proc_filter_enter $result]
      }

      if {[is_response $result]} {
        return $result
      }

      set request $result
      set response [dispatch $request]

    } on error {err opts} {

      ${log}::error "$err: [dict get $opts -errorinfo]"

      set fail [Response new -status 500 -text "Internal Server Error" -error $err]
      set response [apply_route_recovers $request $fail]

      if {![is_response $response]} {
        set response [apply_object_filter_recover $request $err]
      }

      if {![is_response $response]} {
        set response [apply_proc_filter_recover $request $err]
      }

      if {![is_response $response]} {
        set response $fail
      }
    }

    # the connection becomes a websocket: there is no answer to change
    if {[$response bool websocket]} {
      return $response
    }

    set response [apply_object_filter_leave $request $response]
    set response [apply_proc_filter_leave $request $response]
    apply_route_interceptors $request $response
  }

  proc not_found {} {
    Response new -status 404 -text "Not Found"
  }

  # Find a file below /public
  #
  # Dotfiles and paths that lead out of the public directory (.., symbolic
  # links) are not found.
  proc dispatch_public {method path} {
    variable PublicPaths
    variable PublicExtsEnableds

    if {[string toupper $method] ni {GET HEAD}} {
      set response [Response new -status 405 -text "Method Not Allowed"]
      $response header Allow "GET, HEAD"
      return $response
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
          set response [Response new -status 301]
          set encoded [lmap part $parts { urlencode $part }]
          $response header Location /public/[join $encoded /]/
          return $response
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

      return [Response new -file $real]
    }

    not_found
  }

  # The answer when no route matches the method and the path
  proc dispatch_unmatched {request} {
    variable log

    set path [$request prop path]
    set method [$request prop method]

    # namespace middlewares can answer HEAD and OPTIONS (CORS) by themselves
    if {[string toupper $method] in {HEAD OPTIONS}} {
      foreach middleware [find_ns_middlewares enter $path $method] {
        set result [call_handler {*}$middleware $request]
        if {[is_response $result]} {
          return $result
        } elseif {[is_request $result]} {
          set request $result
        } else {
          return -code error {wrong enter middleware result}
        }
      }
    }

    set allow [find_methods $path]
    if {[llength $allow] == 0} {
      ${log}::debug "404 $method $path"
      return [not_found]
    }

    if {"GET" in $allow} {
      lappend allow HEAD
    }
    lappend allow OPTIONS
    if {[string toupper $method] eq "OPTIONS"} {
      set response [Response new -status 204]
    } else {
      set response [Response new -status 405 -text "Method Not Allowed"]
    }
    $response header Allow [join [lsort -unique $allow] ", "]
    return $response
  }

  proc dispatch {request} {

    variable log
    variable Controllers

    set path [$request prop path]
    set method [$request prop method]

    ${log}::debug "$method $path"

    if {[string match "/public/*" $path]} {
      return [dispatch_public $method $path]
    }

    try {
      set route [route_match $method $path]

      # GET answers HEAD too, the server leaves the body out
      if {$route eq "" && [string toupper $method] eq "HEAD"
          && [llength [find_ns_middlewares enter $path $method]] == 0} {
        set route [route_match GET $path]
      }

      if {$route eq ""} {
        return [dispatch_unmatched $request]
      }

      set is_websocket [$route bool websocket]

      if {![$route can_handle] && !$is_websocket} {
        return -code error "route $path can't be handled"
      }

      $request props \
      params [$route prop params] \
      roles [$route prop roles] \
      route $route

      foreach middleware [$route prop enter] {
        set next [call_handler {*}$middleware $request]
        if {[is_response $next]} {
          return $next
        } elseif {[is_request $next]} {
          set request $next
        } else {
          return -code error {wrong enter middleware result}
        }
      }

      if {$is_websocket} {
        set info [dict create \
                    path $path \
                    params [$request params] \
                    query [$request query] \
                    headers [$request headers] \
                    remote [$request remote]]
        return [Response new -websocket true -ws-handler \
                  [list ::tfast::http::websocket_event [$route prop handler_type] [$route prop handler] $info]]
      }

      if {[$route has_handler]} {

        set response [call_handler [$route prop handler_type] [$route prop handler] $request]

      } else {

        set ctrl [$route prop controller]
        set action [$route prop action]

        if {[dict exists $Controllers $ctrl]} {
          set crtl_instance [dict get $Controllers $ctrl]
        } else {
          set crtl_instance [$ctrl new]
          $crtl_instance controller_configure
          add_controller $crtl_instance
        }

        set response [$crtl_instance dispatch_action $action $request]
      }

      if {![is_response $response]} {
        set response [parse_response $request $response]
      }

      foreach middleware [$route prop leave] {
        set response [call_handler {*}$middleware $request $response]
        if {![is_response $response]} {
          return -code error {wrong leave middleware result}
        }
      }

      return $response

    } finally {
      if {[info exists route] && [info object isa object $route]} {
        $route destroy
      }
    }
  }

  # Deliver an event of a websocket to the handler of its route
  # @param info dict {path params query headers remote}, the data of open
  proc websocket_event {code_type code info event sock data} {
    if {$event eq "open"} {
      set data $info
    }
    call_handler $code_type $code $event $sock $data
  }

  # Build a response from a list
  #
  # {200 {body content} text/plain {headers}}
  # {text {body} -headers {} -status {}}
  # {json {body} -headers {} -status {}}
  # {html {body} -headers {} -status {}}
  proc parse_response {request response} {

    set n [llength $response]
    set first [lindex $response 0]

    if {$first in {text json html} && $n in {2 4 6}} {
      set resp [Response new -$first [lindex $response 1]]
      foreach {k v} [lrange $response 2 end] {
        switch -- $k {
          -headers { $resp headers $v }
          -status { $resp status $v }
          default { return -code error "invalid response option $k" }
        }
      }
      return $resp
    }

    if {[string is integer -strict $first] && $n <= 4} {
      lassign $response status body ctype headers
      return [Response new -status $status -body $body -content-type $ctype -headers $headers]
    }

    return -code error {invalid response}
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
