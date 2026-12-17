package require TclOO
package require tools

namespace import ::tools::props::*
namespace import ::tools::dicts::*

namespace eval ::tfast::http {

  namespace export Request

  oo::class create Request {

    superclass Props

    # @param args pairs of names and values, the names with or without -
    constructor {args} {
      next method \
        path \
        target \
        raw-body \
        body \
        bodyfile \
        query \
        params \
        headers \
        content-type \
        remote \
        roles \
        route

      ::tfast::http::track [self]

      foreach {k v} $args {
        my prop [string trimleft $k -] $v
      }
    }

    # Get or set a header, whatever the case of its name
    method header {name args} {
      if {[llength $args] > 0} {
        my prop headers [::tfast::http::header_set [my prop headers] $name [lindex $args 0]]
      } else {
        ::tfast::http::header_get [my prop headers] $name
      }
    }

    # Test if is given method
    # @param verb
    method is {verb} {
      string equal -nocase [my prop method] $verb
    }

    # Get or set the body. Of a request that came from the network it is
    # text (from UTF-8) when the content type is, else bytes
    method body {args} {
      if {[llength $args] == 0 && ![my present body] && [my present bodyfile]} {
        my prop body [::tfast::http::decode_body [my prop content-type] [my raw-body]]
      }
      my prop body {*}$args
    }

    # The body as it came, bytes
    method raw-body {} {
      if {![my present bodyfile]} {
        return [my prop raw-body]
      }
      set ch [open [my prop bodyfile] rb]
      try {
        read $ch
      } finally {
        close $ch
      }
    }

    # The file of a body too large for the memory buffer, "" without one.
    # It is removed after the answer, unless it was moved
    method bodyfile {} {
      my prop bodyfile
    }

    method headers {args} {
      my prop headers {*}$args
    }

    method method {args} {
      my prop method {*}$args
    }

    method path {} {
      my prop path
    }

    method content-type {args} {
      my prop content-type {*}$args
    }

    # The address of the client
    method remote {} {
      my prop remote
    }

    # The query, a dict, or one of its values
    method query {args} {
      my Lookup [my prop query] {*}$args
    }

    # The parameters of the route (/user/:id), a dict, or one of them
    method params {args} {
      my Lookup [my prop params] {*}$args
    }

    # The fields of a urlencoded form, a dict, or one of them
    method form {args} {
      set d {}
      if {[string match -nocase application/x-www-form-urlencoded* [my prop content-type]]} {
        set d [::tfast::http::parse_query [my raw-body]]
      }
      my Lookup $d {*}$args
    }

    # One parameter: of the route, else of the form, else of the query
    method param {name {default {}}} {
      foreach d [list [my prop params] [my form] [my prop query]] {
        if {[dict exists $d $name]} {
          return [dict get $d $name]
        }
      }
      return $default
    }

    # The cookies, a dict, or one of them
    method cookies {args} {
      my Lookup [::tfast::http::parse_cookies [my header Cookie]] {*}$args
    }

    # The parts of a multipart/form-data body
    # @return list of dicts {name N filename F type T data BYTES}
    method multipart {} {
      ::tfast::http::parse_multipart [my prop content-type] [my raw-body]
    }

    # @param args ?name? ?default?
    method Lookup {d args} {
      if {[llength $args] == 0} {
        return $d
      }
      lassign $args name default
      dict getdef $d $name $default
    }
  }

  # The text of a body whose content type is text, or the same bytes
  proc decode_body {content_type data} {
    if {[regexp -nocase {^(text/|application/(json|javascript|xml|x-www-form-urlencoded|[^;]*\+(json|xml)))} $content_type]} {
      return [encoding convertfrom -profile replace utf-8 $data]
    }
    return $data
  }
}
