# http_util.tcl -- URLs, forms, cookies and multipart bodies.  Pure
# functions: nothing here depends on the request being answered.

namespace eval ::tfast::http {

  namespace export \
  urldecode \
  urlencode \
  parse_query

  # Decode %XX sequences (UTF-8)
  # @param s the text
  # @param plus true when + is a space (queries and forms)
  proc urldecode {s {plus 0}} {
    if {$plus} {
      set s [string map {+ { }} $s]
    }
    if {[string first % $s] >= 0} {
      set s [subst -nocommands -novariables \
               [regsub -all {%([0-9A-Fa-f]{2})} [string map {\\ \\\\} $s] {\\u00\1}]]
    }
    encoding convertfrom -profile replace utf-8 $s
  }

  # Encode all but the unreserved characters
  proc urlencode {s} {
    set out ""
    foreach c [split [encoding convertto utf-8 $s] ""] {
      if {[string match {[A-Za-z0-9._~-]} $c]} {
        append out $c
      } else {
        append out [format %%%02X [scan $c %c]]
      }
    }
    return $out
  }

  # Parse a query string or a urlencoded form
  # @param max the most fields (0: no limit); more is a 413
  # @return dict, the last value wins
  proc parse_query {s {max 0}} {
    set d [dict create]
    set n 0
    foreach kv [split $s &] {
      if {$kv eq ""} continue
      if {$max > 0 && [incr n] > $max} {
        status_error 413 "more than $max fields"
      }
      set i [string first = $kv]
      if {$i < 0} {
        dict set d [urldecode $kv 1] ""
      } else {
        dict set d [urldecode [string range $kv 0 $i-1] 1] [urldecode [string range $kv $i+1 end] 1]
      }
    }
    return $d
  }

  # Split a request target (/path?query or http://host/path?query)
  #
  # The path is decoded and its "." and ".." segments are resolved. A slash
  # that came encoded stays as %2F, so it does not look like a separator.
  # @return {path query}, the query not parsed
  proc split_target {target} {
    if {[string index $target 0] ne "/"} {
      regexp {^[A-Za-z][A-Za-z0-9+.-]*://[^/?#]*(.*)$} $target -> target
      if {[string index $target 0] ne "/"} {
        set target /$target
      }
    }

    set query ""
    set target [lindex [split $target #] 0]
    set i [string first ? $target]
    if {$i >= 0} {
      set query [string range $target $i+1 end]
      set target [string range $target 0 $i-1]
    }

    set out {}
    set last ""
    foreach raw [lrange [split $target /] 1 end] {
      set last [urldecode $raw]
      switch -- $last {
        . {}
        .. { set out [lrange $out 0 end-1] }
        default { lappend out [string map {/ %2F} $last] }
      }
    }
    if {$last in {. ..} || ![llength $out]} {
      lappend out ""
    }
    list /[join $out /] $query
  }

  # Parse the Cookie header
  # @return dict, the first value wins
  proc parse_cookies {s} {
    set d [dict create]
    foreach c [split $s ";"] {
      set i [string first = $c]
      if {$i < 0} continue
      set k [string trim [string range $c 0 $i-1]]
      set v [string trim [string range $c $i+1 end]]
      if {[string length $v] > 1 && [string match {"*"} $v]} {
        set v [string range $v 1 end-1]
      }
      if {![dict exists $d $k]} {
        dict set d $k $v
      }
    }
    return $d
  }

  # Value of a Set-Cookie header
  # @param args -maxage S, -path P, -domain D, -secure 0|1, -httponly 0|1,
  #   -samesite Lax|Strict|None
  proc format_cookie {name value args} {
    set o [dict merge {-path / -httponly 1 -samesite Lax -secure 0} $args]
    if {![regexp {^[!#$%&'*+.^_`|~0-9A-Za-z-]+$} $name]} {
      return -code error "bad cookie name \"$name\""
    }
    if {![regexp {^[\x21\x23-\x2b\x2d-\x3a\x3c-\x5b\x5d-\x7e]*$} $value]} {
      return -code error "bad cookie value \"$value\" (urlencode it)"
    }
    set c "$name=$value"
    dict for {k v} $o {
      if {$k in {-path -domain -samesite} && [regexp {[;\x00-\x1f\x7f]} $v]} {
        return -code error "bad cookie $k \"$v\""
      }
      switch -- $k {
        -path { if {$v ne ""} { append c "; Path=$v" } }
        -domain { if {$v ne ""} { append c "; Domain=$v" } }
        -maxage { append c "; Max-Age=[expr {int($v)}]" }
        -secure { if {$v} { append c "; Secure" } }
        -httponly { if {$v} { append c "; HttpOnly" } }
        -samesite { if {$v ne ""} { append c "; SameSite=$v" } }
        default { return -code error "bad cookie option \"$k\"" }
      }
    }
    return $c
  }

  # Parse a multipart/form-data body
  # @param content_type the request's Content-Type, with the boundary
  # @param data the body, bytes
  # @return list of dicts {name N filename F type T data BYTES}
  proc parse_multipart {content_type data} {
    if {![regexp -nocase {^multipart/form-data\s*;.*boundary=(?:"([^"]+)"|([^;\s]+))} $content_type -> b1 b2]} {
      return -code error "not multipart/form-data"
    }
    set delim "--$b1$b2"
    set p [string first $delim $data]
    if {$p < 0} {
      return -code error "multipart: no boundary"
    }
    set parts {}
    while {1} {
      incr p [string length $delim]
      if {[string range $data $p $p+1] eq "--"} break
      set hs [string first "\r\n" $data $p]
      set he [string first "\r\n\r\n" $data $hs]
      if {$hs < 0 || $he < 0} {
        return -code error "multipart: malformed part"
      }
      set part {name "" filename "" type text/plain}
      foreach line [split [string range $data $hs+2 $he-1] \n] {
        set i [string first : $line]
        if {$i < 0} continue
        set k [string tolower [string trim [string range $line 0 $i-1]]]
        set v [encoding convertfrom -profile replace utf-8 [string trim [string range $line $i+1 end]]]
        if {$k eq "content-type"} {
          dict set part type $v
        }
        if {$k eq "content-disposition"} {
          foreach a {name filename} {
            set re [format {(?:^|;)\s*%s=(?:"((?:[^"\\]|\\.)*)"|([^;]*))} $a]
            if {[regexp -nocase $re $v -> q u]} {
              dict set part $a [string trim [string map {\\\" \"} "$q$u"]]
            }
          }
        }
      }
      set ds [expr {$he + 4}]
      set p [string first "\r\n$delim" $data $ds]
      if {$p < 0} {
        return -code error "multipart: unterminated part"
      }
      dict set part data [string range $data $ds $p-1]
      lappend parts $part
      if {[llength $parts] > $::tfast::http::MAXFIELDS} {
        status_error 413 "more than $::tfast::http::MAXFIELDS parts"
      }
      incr p 2
    }
    return $parts
  }

  # Value of a header in a list of names and values, whatever the case
  proc header_get {headers name} {
    foreach {k v} $headers {
      if {[string equal -nocase $k $name]} {
        return $v
      }
    }
    return {}
  }

  # The headers with one set (replaced, whatever the case of its name)
  proc header_set {headers name value} {
    set out {}
    foreach {k v} $headers {
      if {![string equal -nocase $k $name]} {
        lappend out $k $v
      }
    }
    lappend out $name $value
  }
}
