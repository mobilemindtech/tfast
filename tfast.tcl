package provide tfast 1.0

package require Tcl 9
package require logger
package require logger::utils

namespace eval ::tfast {
  variable dir [file dirname [file normalize [info script]]]
}

source [file join $::tfast::dir http mimes.tcl]
source [file join $::tfast::dir http codes.tcl]
source [file join $::tfast::dir http http_util.tcl]
source [file join $::tfast::dir http request.tcl]
source [file join $::tfast::dir http response.tcl]
source [file join $::tfast::dir router router.tcl]
source [file join $::tfast::dir http http_handler.tcl]
source [file join $::tfast::dir http middleware.tcl]
source [file join $::tfast::dir http server.tcl]

# http://www.tcl.tk/man/tcl/TclCmd/prefix.htm

namespace eval ::tfast {

  namespace import ::tfast::http::*
  namespace import ::tfast::router::*

  logger::utils::applyAppender -appender colorConsole

  namespace export \
  tfast \
  render \
  redirect \
  req \
  resp \
  ws_send \
  ws_close

  variable log

  set log [logger::init tfast]

  # Return true if list of values contains any
  # item of list args, orelse false
  # @param values keyvallist
  # @param args list of keys to search
  proc any_option {values args} {
    foreach key $args {
      if {[lsearch $values $key] > -1} {
        return true
      }
    }
    return false
  }

  # Return value of key {name}, orelse default valoe of {def}
  # @param values keyvallist
  # @param name name to find
  # @param default value
  proc get_option {values key {def ""}} {
    set i [lsearch $values $key]
    if {$i > -1} {
      incr i
      return [lindex $values $i]
    }
    return $def
  }

  # Return list of values by key
  # @param values keyvallist
  # @param key key to find
  # @param default value
  # @param x n of items to get
  # eg. given a list {-status 200 {req resp {}}}
  # call get_option_x_args with key = -status and x = 2
  # will results in {200  {req resp {}}}
  proc get_option_list_with_x_args {values key {x 1}} {
    set indexes [lsearch -all $values $key]
    set results {}
    foreach i $indexes {

      if {$x == 1} {
        incr i
        lappend results [lindex $values $i]
      } else {
        set item {}
        for {set j 0} {$j < $x} {incr j} {
          incr i
          lappend item [lindex $values $i]
        }
        lappend results $item
      }
    }
    return $results
  }

  # Return list of values by key
  # @param values keyvallist
  # @param key key to find
  # @param default value
  # @return {code_type {proc|lambda} handler {} action_type {action|middleware}}
  proc get_option_list {values key} {
    get_option_list_with_x_args $values $key
  }

  # Describe a handler
  #
  # @param code name of a proc, or a lambda: {req {}}, {{req} {}},
  #   {req resp {}}, {{req resp} {}}
  # @return {code_type {proc|lambda} handler {} nargs n}
  proc get_code_info {code} {

    if {[llength $code] == 1} {
      set name [uplevel #0 [list namespace which -command [lindex $code 0]]]
      if {$name eq "" || [info procs [namespace origin $name]] eq ""} {
        return -code error "invalid handler, proc not found: $code"
      }
      return [dict create \
                code_type proc \
                handler $name \
                nargs [llength [info args [namespace origin $name]]]]
    }

    if {[llength $code] == 2} {
      lassign $code params body
    } else {
      set params [lrange $code 0 end-1]
      set body [lindex $code end]
    }

    set nargs [llength $params]
    if {$nargs < 1 || $nargs > 3} {
      return -code error "invalid handler args $nargs: $code"
    }
    dict create code_type lambda handler [list $params $body] nargs $nargs
  }

  # The command prefix that calls a handler (described by get_code_info)
  proc handler_cmd {info} {
    if {[dict get $info code_type] eq "proc"} {
      return [list [dict get $info handler]]
    }
    list apply [dict get $info handler]
  }

  # The command prefix of a handler that must receive n args
  proc get_handler {code n what} {
    set info [get_code_info $code]
    if {[dict get $info nargs] != $n} {
      return -code error "invalid $what, expected $n args: $code"
    }
    handler_cmd $info
  }

  # Is it a middleware of middleware.tcl, a dict {enter H ?leave H?
  # ?recover H?}, rather than a handler?
  proc is_spec {code} {
    if {[llength $code] < 2 || [llength $code] % 2 || [llength $code] > 6} { return 0 }
    foreach {k v} $code {
      if {$k ni {enter leave recover}} { return 0 }
    }
    return 1
  }

  proc cmd_route {method args} {
    add_route $method [lindex $args 0] {*}[lrange $args 1 end]
  }

  proc show_help {} {
    puts ""
    puts "Usage: tfast <cmd> \[options\]"
    puts ""
    puts "Command:"
    puts "  * Http methods:"
    puts {    tfast get /path {req { render -text "hello"}}}
    puts {    tfast head * {req { render }}}
    puts {    tfast options * {req { render }}}
    puts {    tfast post /path {req { render -text [req body $req]}}}
    puts {    tfast put /path {req { render -text [req body $req]}}}
    puts {    tfast delete /path {req { render }}}
    puts {    tfast patch /path {req { render -text "hello"}}}
    puts {    tfast * /path {req { render -text "hello"}}}
    puts ""
    puts "  *Middleware:"
    puts ""
    puts "    Enter middleware receives the request and can return a request or response. If return a response so return immediately"
    puts {    tfast ns /path -enter {req {}}}
    puts "    Leave middleware receives the request and the response and can return a response"
    puts ""
    puts {    tfast ns /path -leave {req resp {}}}
    puts "    We too define routes with middlewares: the last handler with one arg is the action"
    puts {    tfast get / \
      {req {}} \
      {req {}} \
      {req {}} \
      {req resp {}}
    }
    puts ""
    puts "  * Interceptor:"
    puts ""
    puts "    Interceptors can be defined by path or status code and path"
    puts "    It receive the request and the response and can return a response"
    puts ""
    puts {    tfast ns /path -recover {req resp {}} # catch all on /path}
    puts {    tfast 500 * {req resp {}} # catch all status 500}
    puts ""
    puts "  * Websocket:"
    puts ""
    puts {    tfast websocket /ws {event sock data { if {$event == "text"} { ws_send $sock $data } }}}
    puts ""
    puts "use: middlewares for a namespace (see ::tfast::middleware)"
    puts {    tfast use /api [cors] [security_headers] [bearer_auth check my_check]}
    puts "cleanup: cleanup routes"
    puts {    tfast cleanup}
    puts "route match <method> <path>: what answers, a dict (path, params, enter, leave...), or an empty string"
    puts {  tfast route match get /path }
    puts "print -routes -interceptors -middlewares -all: print router configs"
    puts {  tfast print -all}
    puts "ns: register namespace routes, interceptors and middlewares"
    puts {
      tfast ns * \
    -enter {req {}} \
    -leave {req resp {}} \
    -status 400 {req resp {}} \
    -recover {req resp {}}

      tfast ns /user {
        enter / {req {}}
        401 / {req resp {}}
        get / {req {}}
        get /:id {req {}}
        post / {req {}}
        put / {req {}}
        delete /:id {req {}}
        ns /nested {
          get / {req {}}
        }
      }
    }
    puts "serve ?-host localhost? ?-port 3000? ?-workers 1? ?-app FILE? ?-log FILE|-? ?-maxconn n? ?-maxperip n? ?-maxbody bytes? ?-maxform bytes? ?-grace ms? ?-console 0|1?: start the server"
    puts "stop: stop the server"
    puts ""
  }

  #
  # @param cmd match
  # @param args to match use: method path
  proc tfast {cmd args} {
    switch $cmd {
      get - head - options - post - put - delete - patch - any - * {
        if {$cmd == "*"} {
          set cmd any
        }
        cmd_route $cmd {*}$args
      }
      websocket {
        if {[llength $args] < 2} {
          return -code error "usage: tfast websocket path ?enter ...? handler"
        }
        add_websocket [lindex $args 0] [lindex $args end] {*}[lrange $args 1 end-1]
      }
      enter - leave {
        lassign $args path handler
        add_middleware $path $cmd any $handler
      }
      recover {
        lassign $args path handler
        add_recover_interceptor $path $handler
      }
      cleanup {
        router_cleanup
      }
      route {
        lassign $args type method path
        switch $type {
          match {
            route_info $method $path
          }
          default {
            return -code error "invalid option $type. use match <method> <path>"
          }
        }
      }
      use {
        use {*}$args
      }
      register {
        foreach {it arg1 arg2} $args {
          switch $it {
            public {
              switch $arg1 {
                extension {
                  set exts [split $arg2 ,]
                  set exts [lsearch -all -inline -not -exact $exts {}]
                  if {[llength $exts] == 0} {
                    return -code error "invalid arg. enter with a valid extension"
                  }
                  foreach it $exts {
                    register_public_extension $it
                  }
                }
                dir {
                  if {![file exists $arg2]} {
                    return -code error "invalid arg. public dir does not exists"
                  }
                  register_public_path $arg2
                }
                default {
                  return -code error "invalid option. use register public <extension|dir> <ext or dir>"
                }
              }
            }
            filter {
              switch $arg1 {
                proc {
                  register_filter_proc $arg2
                }
                instance {
                  register_filter_instance $arg2
                }
                default {
                  return -code error "invalid option. use register filter <proc|instance> <proc os instance>"
                }
              }
            }
            default {
              return -code error "invalid option. use register <public|filter> \[options\]"
            }
          }
        }
      }
      print {
        foreach it $args {
          switch -- $it {
            -routes {
              print_routes
            }
            -interceptors {
              print_interceptors
            }
            -middlewares {
              print_middlewares
            }
            -all {
              print_routes
              print_middlewares
              print_interceptors
              print_debug
            }
            default {
              return -code error "invalid option $it. use -routes | -interceptors | -middlewares"
            }
          }
        }
      }
      ns {
        set path [lindex $args 0]
        set route_args [lrange $args 1 end]

        if {[any_option $args -enter -leave -recover -status -method]} {
          # use add middleware options to ns
          add_ns_middleware $path {*}$route_args
          return
        }

        # ns dsl
        foreach {type rpath handler} [lindex $route_args 0] {

          set rpath $path$rpath

          switch $type {
            enter - leave {
              add_middleware $rpath $type any $handler
            }
            use {
              use $rpath $handler
            }
            recover {
              add_recover_interceptor $rpath $handler
            }
            get - head - options - post - put - delete - patch - any - * - websocket {
              tfast $type $rpath $handler
            }
            ns {
              tfast ns $rpath $handler
            }
            default {
              add_others_types $type $rpath $handler
            }
          }
        }
      }
      serve {
        serve {*}$args
      }
      stop {
        ::tfast::http::server::stop
      }
      help {
        show_help
      }
      default {
        lassign $args path handler
        add_others_types $cmd $path $handler
      }
    }
  }

  # @param type route type get post * get,post get|post 500 etc..
  # @param poth
  # @param handler lambda or proc
  proc add_others_types {type path handler} {

    set codes [get_codes]

    if {[dict exists $codes $type]} {
      add_status_code_interceptor $path $type $handler
      return
    }

    # is going to here, type is unknown so should be a verb or verbs..
    set methods [get_methods $type]
    if {[llength $methods] < 2} {
      return -code error "unknown NS handler type: $type"
    }

    foreach it $methods {
      tfast $it $path $handler
    }

  }

  proc get_methods {method} {
    if {[string match *,* $method]} {
      split $method ,
    } elseif {[string match *\|* $method]} {
      split $method |
    } elseif {$method == "*" || $method == ""} {
      list any
    } else {
      list $method
    }
  }

  # @param path
  # @param args {-enter {} -leave {} -recover {} -method {} -status <code> {}}
  proc add_ns_middleware {path args} {
    set enter_list [get_option_list $args -enter]
    set leave_list [get_option_list $args -leave]
    set recover_list [get_option_list $args -recover]
    set status_list [get_option_list_with_x_args $args -status 2]
    set methods [get_methods [get_option $args -method]]

    foreach mtd $methods {
      foreach it $enter_list {
        add_middleware $path enter $mtd $it
      }
      foreach it $leave_list {
        add_middleware $path leave $mtd $it
      }
    }

    foreach it $recover_list {
      add_recover_interceptor $path $it
    }

    foreach it $status_list {
      lassign $it status code
      add_status_code_interceptor $path $status $code
    }
  }

  # @param path
  # @param type enter,leave
  # @method verb
  # @code {req {}} to enter, {req resp {}} to leave
  proc add_middleware {path type method code} {
    set n [expr {$type eq "enter" ? 1 : 2}]
    register_ns_middleware $path $type $method [get_handler $code $n "$type middleware"]
  }

  # Middlewares for a namespace: those of middleware.tcl, or handlers
  # (one argument: enter; two: leave)
  # tfast use PATH ?-method METHODS? MIDDLEWARE ...
  proc use {path args} {
    set methods any
    if {[lindex $args 0] eq "-method"} {
      set methods [get_methods [lindex $args 1]]
      set args [lrange $args 2 end]
    }
    if {![llength $args]} {
      return -code error "use: no middleware. use: tfast use PATH ?-method M? MIDDLEWARE ..."
    }
    foreach mw $args {
      if {[is_spec $mw]} {
        foreach mtd $methods {
          if {[dict exists $mw enter]} { add_middleware $path enter $mtd [dict get $mw enter] }
          if {[dict exists $mw leave]} { add_middleware $path leave $mtd [dict get $mw leave] }
        }
        if {[dict exists $mw recover]} { add_recover_interceptor $path [dict get $mw recover] }
        continue
      }
      set n [dict get [get_code_info $mw] nargs]
      if {$n ni {1 2}} { return -code error "use: a middleware has 1 (enter) or 2 (leave) args: $mw" }
      foreach mtd $methods {
        add_middleware $path [expr {$n == 1 ? "enter" : "leave"}] $mtd $mw
      }
    }
  }

  # @param path
  # @param code {req resp {}}
  proc add_recover_interceptor {path code} {
    register_ns_recover_interceptor $path [get_handler $code 2 "recover interceptor"]
  }

  # @param path
  # @param status http status code
  # @param code {req resp {}}
  proc add_status_code_interceptor {path status code} {
    register_ns_status_code_interceptor $path $status [get_handler $code 2 "status interceptor"]
  }

  # A route: its handlers are enter middlewares, the action (the last
  # with one argument) and leave middlewares (two arguments); middlewares
  # of middleware.tcl can come among them
  proc add_route {method path args} {
    set items {}
    foreach code $args {
      if {[is_spec $code]} {
        if {[dict exists $code recover]} { return -code error "a route takes no recover middleware: $code" }
        if {[dict exists $code enter]} { lappend items enter [get_handler [dict get $code enter] 1 "enter middleware"] }
        if {[dict exists $code leave]} { lappend items leave [get_handler [dict get $code leave] 2 "leave middleware"] }
        continue
      }
      set info [get_code_info $code]
      switch -- [dict get $info nargs] {
        1 { lappend items one [handler_cmd $info] }
        2 { lappend items leave [handler_cmd $info] }
        default { return -code error "invalid route handler: $code" }
      }
    }
    set last -1
    set i 0
    foreach {type cmd} $items {
      if {$type eq "one"} { set last $i }
      incr i
    }
    if {$last < 0} {
      return -code error "invalid action"
    }
    set enter {}
    set leave {}
    set i 0
    foreach {type cmd} $items {
      if {$i == $last} {
        set action $cmd
      } elseif {$type eq "leave"} {
        lappend leave $cmd
      } else {
        lappend enter $cmd
      }
      incr i
    }
    register_route $method $path $action $enter $leave 0 [lindex $args end]
  }

  # Register a websocket
  # @param handler {event sock data {}}. event is open (data is a dict with
  #   path, params, query, headers, remote and ctx), text, binary or close
  # @param args enter middlewares {req} of this route, run before the upgrade
  proc add_websocket {path handler args} {
    set enter [lmap mw $args { get_handler $mw 1 "enter middleware" }]
    register_route get $path [get_handler $handler 3 "websocket handler"] $enter {} 1 $handler
  }

  # Send a message to a websocket
  # @param type text or binary
  # @return false when it is closed
  proc ws_send {sock data {type text}} {
    ::tfast::http::server::wssend $sock $data $type
  }

  # Close a websocket
  proc ws_close {sock {code 1000} {reason ""}} {
    ::tfast::http::server::wsclose $sock $code $reason
  }

  # Start the server, returns when it stops
  # @param args -host -port -workers -app -log -maxconn -maxperip -maxbody
  #   -grace -console
  proc serve {args} {
    if {[llength $args] % 2} {
      return -code error "serve: option without a value"
    }
    set opts [dict create]
    foreach {k v} $args {
      if {$k eq "-backend"} {
        return -code error "serve: -backend was removed, the server is always tjit"
      }
      if {![string match -* $k]} {
        return -code error "serve: expected an option but got \"$k\""
      }
      dict set opts [string range $k 1 end] $v
    }
    ::tfast::http::server::serve $opts
  }

  proc render {args} {
    ::tfast::http::render {*}$args
  }

  proc redirect {url {status 302}} {
    ::tfast::http::redirect $url $status
  }
}