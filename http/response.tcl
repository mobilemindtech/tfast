package require TclOO
package require tools

namespace import ::tools::props::*
namespace import ::tools::dicts::*

namespace eval ::tfast::http {

  namespace export Response

  oo::class create Response {

    superclass Props

    # @param args pairs of names and values, the names with or without -
    constructor {args} {

      next body \
        headers \
        status \
        content-type \
        file \
        binary \
        stream \
        error \
        websocket \
        ws-handler \
        tpl-name \
        tpl-path \
        tpl-text \
        tpl-json \
        tpl-json-list \
        ctx \
        controller \
        action

      ::tfast::http::track [self]

      my prop status 200
      my prop headers {}

      set ctype {}
      set default text/plain

      foreach {k v} $args {
        set k [string trimleft $k -]
        switch -- $k {
          json {
            my prop body $v
            set default application/json
          }
          text {
            my prop body $v
            set default text/plain
          }
          html {
            my prop body $v
            set default text/html
          }
          binary {
            # bytes, sent as they are
            my props body $v binary true
            set default application/octet-stream
          }
          file {
            # the content type comes from the extension
            my prop file $v
            set default {}
          }
          model {
            my prop ctx $v
          }
          view - tpl-name {
            my prop tpl-name $v
            set default text/html
          }
          tpl-path - tpl-text {
            my prop $k $v
            set default text/html
          }
          tpl-json {
            my prop tpl-json $v
            set default application/json
          }
          content-type {
            set ctype $v
          }
          default {
            my prop $k $v
          }
        }
      }

      my prop content-type [expr {$ctype ne "" ? $ctype : $default}]
    }

    method body {args} {
      my prop body {*}$args
    }

    method status {args} {
      my prop status {*}$args
    }

    # Get or set a header, whatever the case of its name
    method header {name args} {
      if {[llength $args] > 0} {
        my prop headers [::tfast::http::header_set [my prop headers] $name [lindex $args 0]]
      } else {
        ::tfast::http::header_get [my prop headers] $name
      }
    }

    method headers {args} {
      my prop headers {*}$args
    }

    method content-type {args} {
      my prop content-type {*}$args
    }

    # Add a cookie
    # @param args see format_cookie
    method cookie {name value args} {
      my prop headers [list {*}[my prop headers] \
                         Set-Cookie [::tfast::http::format_cookie $name $value {*}$args]]
      return [self]
    }
  }
}
