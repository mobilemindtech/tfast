# router.tcl -- the routes, in a trie of path segments, and the middlewares
# and interceptors of the namespaces.
#
# A route is registered once as a record (Route) in a list, by id; the trie
# leads from the segments of a path to the ids of the routes that match it,
# so that finding a route does not depend on how many there are.
#
#   node: {s STATIC p PARAMS w WILD r ROUTES}
#     s  dict: segment in lower case -> node
#     p  flat list: name pattern node ... (pattern "" any segment, else
#        an anchored regular expression)
#     w  ids of the routes whose path ends in /* here
#     r  ids of the routes whose path ends here
#
# The rule of the README: the route whose path is the same (letter case
# included) wins, else the first registered that matches.

package require logger 0.3
package require tjit

namespace eval ::tfast::router {

  namespace import ::tjit::data::record

  namespace export \
    router_cleanup \
    register_route \
    register_ns_middleware \
    register_ns_recover_interceptor \
    register_ns_status_code_interceptor \
    route_match \
    route_info \
    find_recovers \
    find_interceptors \
    find_ns_middlewares \
    has_ns_middleware \
    has_interceptors \
    find_methods \
    ns_match \
    path_segments \
    print_routes \
    print_interceptors \
    print_middlewares \
    get_routes

  # id        its index in Routes
  # path      as registered (/user/:id)
  # methods   in upper case; empty: any
  # handler   the handler as given (for print)
  # cmd       the command prefix that answers: called with the request
  # enter     command prefixes of the route's enter middlewares
  # leave     and of its leave middlewares
  # ws        a websocket: cmd gets event sock data
  record Route {
    id:int path:string methods:list handler:obj cmd:list
    {enter:list {}} {leave:list {}} {ws:bool 0}
  }

  variable log [logger::init tfast::router]
  variable Routes {}
  variable Root {s {} p {} w {} r {}}
  # the namespaces: {SEGMENTS METHOD CMD} (METHOD in upper case, ANY for
  # all), {SEGMENTS CMD}, {SEGMENTS STATUS CMD}
  variable NsEnter {}
  variable NsLeave {}
  variable NsRecover {}
  variable NsStatus {}
  # the statuses that have an interceptor: most answers have none
  variable Statuses {}

  proc router_cleanup {} {
    variable Routes {}
    variable Root {s {} p {} w {} r {}}
    variable NsEnter {}
    variable NsLeave {}
    variable NsRecover {}
    variable NsStatus {}
    variable Statuses {}
  }

  proc get_routes {} {
    variable Routes
    return $Routes
  }

  # ---- registering

  # The parts of the path of a route
  # @return list of {s SEGMENT} (lower case), {p NAME PATTERN}, {w}
  proc route_parts {path} {
    set parts {}
    set segs [split $path /]
    set n [llength $segs]
    for {set i 0} {$i < $n} {incr i} {
      set seg [lindex $segs $i]
      if {$seg eq ""} continue
      if {[string index $seg 0] eq ":"} {
        if {![regexp {^:([A-Za-z_][\w-]*)(?:\((.*)\))?$} $seg -> name re]} {
          return -code error "bad parameter \"$seg\" in route $path: :name or :name(regexp)"
        }
        set pattern ""
        if {$re ne ""} {
          set pattern "^(?:$re)\$"
          if {[catch {regexp -nocase $pattern ""} e]} {
            return -code error "bad regular expression of \"$seg\" in route $path: $e"
          }
        }
        lappend parts [list p $name $pattern]
      } elseif {$seg eq "*" && $i == $n - 1} {
        lappend parts [list w]
      } else {
        lappend parts [list s [string tolower $seg]]
      }
    }
    return $parts
  }

  # node with route id below it, along parts from i
  proc Insert {node parts i id} {
    if {$i == [llength $parts]} {
      dict lappend node r $id
      return $node
    }
    set part [lindex $parts $i]
    switch -- [lindex $part 0] {
      s {
        set seg [lindex $part 1]
        set child [dict getdef [dict get $node s] $seg {s {} p {} w {} r {}}]
        dict set node s $seg [Insert $child $parts [expr {$i + 1}] $id]
      }
      p {
        lassign $part - name pattern
        set p [dict get $node p]
        set k -1
        for {set j 0} {$j < [llength $p]} {incr j 3} {
          if {[lindex $p $j] eq $name && [lindex $p $j+1] eq $pattern} {
            set k [expr {$j + 2}]
            break
          }
        }
        if {$k < 0} {
          lappend p $name $pattern {s {} p {} w {} r {}}
          set k [expr {[llength $p] - 1}]
        }
        lset p $k [Insert [lindex $p $k] $parts [expr {$i + 1}] $id]
        dict set node p $p
      }
      w {
        dict lappend node w $id
      }
    }
    return $node
  }

  # Register a route
  # @param methods list in any case; any (or empty) for all
  # @param cmd command prefix of the action
  # @param enter, leave command prefixes of the route's middlewares
  # @param handler as given, for print
  proc register_route {methods path cmd enter leave {ws 0} {handler ""}} {
    variable Routes
    variable Root
    set ms {}
    foreach m $methods {
      set m [string toupper $m]
      if {$m in {ANY *}} { set ms {}; break }
      lappend ms $m
    }
    set parts [route_parts $path]
    set id [llength $Routes]
    lappend Routes [Route new id $id path $path methods $ms handler $handler cmd $cmd \
                      enter $enter leave $leave ws $ws]
    set Root [Insert $Root $parts 0 $id]
    return $id
  }

  # @param order enter or leave
  # @param method a method, or any
  proc register_ns_middleware {path order method cmd} {
    variable NsEnter
    variable NsLeave
    set item [list [path_segments $path] [string toupper $method] $cmd]
    switch -- $order {
      enter { lappend NsEnter $item }
      leave { lappend NsLeave $item }
      default { return -code error "unknown middleware order $order" }
    }
  }

  proc register_ns_recover_interceptor {path cmd} {
    variable NsRecover
    lappend NsRecover [list [path_segments $path] $cmd]
  }

  proc register_ns_status_code_interceptor {path status cmd} {
    variable NsStatus
    variable Statuses
    lappend NsStatus [list [path_segments $path] $status $cmd]
    dict set Statuses $status 1
  }

  # ---- matching

  # the segments of a path that are not empty
  tjit::proc path_segments {path} {
    lsearch -all -inline -not -exact [split $path /] {}
  }

  # Does a namespace (its segments) hold a path (its segments)? /api holds
  # /api and all below it, * everything, :id any one segment
  tjit::proc segs_match {nsegs psegs} int {
    set n [llength $psegs]
    set i 0
    foreach part $nsegs {
      if {$part eq "*"} { return 1 }
      if {$i >= $n} { return 0 }
      if {[string index $part 0] ne ":" && ![string equal -nocase $part [lindex $psegs $i]]} {
        return 0
      }
      incr i
    }
    return 1
  }

  proc ns_match {ns path} {
    segs_match [path_segments $ns] [path_segments $path]
  }

  # The middlewares of the namespaces that hold a path
  # @param type enter or leave
  # @param psegs the segments of the path
  # @param method in upper case
  # @return list of command prefixes
  tjit::proc find_ns_middlewares {type psegs method} {
    variable NsEnter
    variable NsLeave
    set out {}
    foreach it [expr {$type eq "enter" ? $NsEnter : $NsLeave}] {
      lassign $it nsegs m cmd
      if {($m eq "ANY" || $m eq $method) && [segs_match $nsegs $psegs]} {
        lappend out $cmd
      }
    }
    return $out
  }

  # Is there an enter middleware of a namespace for exactly this method?
  tjit::proc has_ns_middleware {psegs method} int {
    variable NsEnter
    foreach it $NsEnter {
      lassign $it nsegs m
      if {$m eq $method && [segs_match $nsegs $psegs]} { return 1 }
    }
    return 0
  }

  tjit::proc find_recovers {psegs} {
    variable NsRecover
    set out {}
    foreach it $NsRecover {
      lassign $it nsegs cmd
      if {[segs_match $nsegs $psegs]} { lappend out $cmd }
    }
    return $out
  }

  tjit::proc has_interceptors {status} {
    variable Statuses
    dict exists $Statuses $status
  }

  # the interceptors of a status for a path (or of every status, with *)
  tjit::proc find_interceptors {psegs status} {
    variable NsStatus
    set out {}
    foreach it $NsStatus {
      lassign $it nsegs st cmd
      if {($st == $status || $status eq "*") && [segs_match $nsegs $psegs]} {
        lappend out $cmd
      }
    }
    return $out
  }

  # The routes that match a path, whatever the method
  # @return flat list: id params id params ...
  tjit::proc Walk {path} {
    variable Root
    set segs [lrange [split $path /] 1 end]
    set trail 0
    if {[llength $segs] && [lindex $segs end] eq ""} {
      set segs [lrange $segs 0 end-1]
      set trail 1
    }
    set n [llength $segs]
    set out {}
    # depth first: {node index params}
    set stack [list [list $Root 0 {}]]
    while {[llength $stack]} {
      lassign [lindex $stack end] node i params
      set stack [lrange $stack 0 end-1]
      set wild [dict get $node w]
      if {[llength $wild]} {
        set rest [join [lrange $segs $i end] /]
        if {$trail && $i < $n} { append rest / }
        set wp $params
        dict set wp * [string map {%2F /} $rest]
        foreach id $wild { lappend out $id $wp }
      }
      if {$i == $n} {
        foreach id [dict get $node r] { lappend out $id $params }
        continue
      }
      set seg [lindex $segs $i]
      set next [expr {$i + 1}]
      set static [dict get $node s]
      set key [string tolower $seg]
      if {[dict exists $static $key]} {
        lappend stack [list [dict get $static $key] $next $params]
      }
      foreach {name pattern child} [dict get $node p] {
        if {$pattern eq "" ? $seg ne "" : [regexp -nocase $pattern $seg]} {
          set pp $params
          # a slash that came encoded (see split_target)
          dict set pp $name [string map {%2F /} $seg]
          lappend stack [list $child $next $pp]
        }
      }
    }
    return $out
  }

  # Find the route of a method and path
  # @param method in upper case
  # @return {} or a dict {route ROUTE params PARAMS}
  tjit::proc route_match {method path} {
    variable Routes
    set best -1
    set exact 0
    set found {}
    foreach {id params} [Walk $path] {
      set r [Route from [lindex $Routes $id]]
      set ms [dict get $r methods]
      if {[llength $ms] && $method ni $ms} continue
      set e [expr {[dict get $r path] eq $path}]
      if {$best < 0 || ($e && !$exact) || ($e == $exact && $id < $best)} {
        set best $id
        set exact $e
        set found $params
      }
    }
    if {$best < 0} { return {} }
    list route [lindex $Routes $best] params $found
  }

  # The methods of the routes that match a path
  tjit::proc find_methods {path} {
    variable Routes
    set out {}
    foreach {id -} [Walk $path] {
      set r [Route from [lindex $Routes $id]]
      lappend out {*}[dict get $r methods]
    }
    lsort -unique $out
  }

  # What answers a method and path, for tfast route match
  # @return {} or a dict {path methods handler params websocket enter
  #   leave recovers interceptors}
  proc route_info {method path} {
    set method [string toupper $method]
    set m [route_match $method $path]
    if {$m eq ""} { return {} }
    set r [dict get $m route]
    set psegs [path_segments $path]
    set statuses {}
    foreach it $::tfast::router::NsStatus {
      lassign $it nsegs st cmd
      if {[segs_match $nsegs $psegs]} { dict lappend statuses $st $cmd }
    }
    dict create path [dict get $r path] methods [dict get $r methods] \
      handler [dict get $r handler] params [dict get $m params] websocket [dict get $r ws] \
      enter [list {*}[dict get $r enter] {*}[find_ns_middlewares enter $psegs $method]] \
      leave [list {*}[dict get $r leave] {*}[find_ns_middlewares leave $psegs $method]] \
      recovers [find_recovers $psegs] interceptors $statuses
  }

  # ---- print

  proc print_routes {} {
    variable Routes
    puts "::> Routes"
    puts "::>"
    if {[llength $Routes] == 0} {
      puts "::> 0 routes"
    }
    foreach r $Routes {
      set ms [join [dict get $r methods] ,]
      if {$ms eq ""} { set ms ANY }
      puts "::> $ms [dict get $r path] -> [dict get $r handler]"
    }
    puts "::>"
  }

  proc print_interceptors {} {
    variable NsStatus
    variable NsRecover
    puts "::> Interceptors"
    puts "::>"
    if {[llength $NsStatus] == 0 && [llength $NsRecover] == 0} {
      puts "::> 0 interceptors"
    }
    foreach it $NsStatus {
      lassign $it nsegs st cmd
      puts "::> $st /[join $nsegs /] -> $cmd"
    }
    foreach it $NsRecover {
      lassign $it nsegs cmd
      puts "::> recover /[join $nsegs /] -> $cmd"
    }
    puts "::> "
  }

  proc print_middlewares {} {
    variable NsEnter
    variable NsLeave
    puts "::> Middlewares"
    puts "::>"
    if {[llength $NsEnter] == 0 && [llength $NsLeave] == 0} {
      puts "::> 0 middlewares"
    }
    foreach type {enter leave} list [list $NsEnter $NsLeave] {
      foreach it $list {
        lassign $it nsegs m cmd
        puts "::> $m /[join $nsegs /] $type $cmd"
      }
    }
  }
}
