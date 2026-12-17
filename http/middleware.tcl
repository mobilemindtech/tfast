namespace eval ::tfast::http::middleware {

  namespace export cors cors_leave

  # Enter middleware that answers CORS preflight requests. Use it with
  # -method options, as it always answers
  #
  # cors origin * methods * headers * max-age 3600
  proc cors {args} {
    list req "::tfast::http::middleware::preflight [list $args]"
  }

  # Leave middleware that adds the CORS headers to the answers
  #
  # cors_leave origin *
  proc cors_leave {args} {
    list {req resp} "::tfast::http::middleware::allow_origin [list $args] \$resp"
  }

  proc preflight {options} {
    set resp [::tfast::http::Response new -status 200]
    allow_origin $options $resp
    foreach {option header} {
      methods Access-Control-Allow-Methods
      headers Access-Control-Allow-Headers
      max-age Access-Control-Max-Age
    } {
      if {[dict exists $options $option]} {
        $resp header $header [dict get $options $option]
      }
    }
    return $resp
  }

  proc allow_origin {options resp} {
    if {[dict exists $options origin]} {
      set origin [dict get $options origin]
      $resp header Access-Control-Allow-Origin $origin
      if {$origin ne "*"} {
        $resp header Vary Origin
      }
    }
    return $resp
  }
}
