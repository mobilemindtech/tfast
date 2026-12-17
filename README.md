# tfast

A small web framework for Tcl 9: routes, middlewares, interceptors and
websockets, on its own multi-threaded HTTP/1.1 server compiled with
[tjit](https://github.com/mobilemindtech/tjit).

```tcl
package require tfast
namespace import ::tfast::*

tfast get / {req {
  render -text {hello, tfast!!}
}}

tfast get /hello/:name {req {
  render -text "hello, [$req params name]"
}}

tfast serve -port 3000
```


- [Install](#install)
- [Routes](#routes)
- [Request](#request)
- [Response](#response)
- [Middlewares](#middlewares)
- [Interceptors](#interceptors)
- [Namespaces](#namespaces)
- [Websockets](#websockets)
- [Public files](#public-files)
- [CORS](#cors)
- [Filters](#filters)
- [Server](#server)
- [Other commands](#other-commands)
- [Tests](#tests)

## Install

It needs Tcl 9, the Thread extension, tcllib (`logger`, and `sha1` for
websockets), [tjit](https://github.com/mobilemindtech/tjit) and
[tcl-tools](https://github.com/mobilemindtech/tcl-tools). With
[tclp](https://github.com/mobilemindtech/tclp), the last two come from
`tclp.yaml`.

`package require tfast` works when the folder is below one of `auto_path`;
`source /path/to/tfast.tcl` always does.

## Routes

```tcl
tfast get /path {req { render -text hello }}
tfast post /path {req { render -text [$req body] }}
tfast get,post /both {req { render }}
tfast * /any {req { render }}
```

The methods are `get`, `head`, `options`, `post`, `put`, `delete`, `patch`
and `any` (or `*`), several joined with `,` or `|`.

A handler is a lambda (`{req {...}}` or `{{req} {...}}`) or the name of a
proc with the same arguments. It runs in the global namespace. One that does
not exist, or has the wrong number of arguments, is an error when the route
is registered.

| Path | Matches |
|---|---|
| `/user/me` | that path, with or without a `/` at the end |
| `/user/:id` | one segment: `$req params id` |
| `/user/:id([0-9]+)` | one segment that matches the regular expression. Write it inside braces |
| `/files/*` | the rest of the path: `$req params *` |
| `*` | every path |

A route with exactly the path of the request wins; else the first registered
that matches. Letter case is ignored.

Without a route for the path the answer is 404; with one for other methods,
405 with `Allow`. `HEAD` is answered by the `GET` route, and `OPTIONS` by the
list of methods, unless they have routes of their own.

## Request

| Method | Result |
|---|---|
| `$req method`, `$req path` | `GET`, `/user/1` (decoded, `..` resolved) |
| `$req is post` | true for that method |
| `$req params ?name? ?default?` | parameters of the route |
| `$req query ?name? ?default?` | query string |
| `$req form ?name? ?default?` | urlencoded form |
| `$req param name ?default?` | from the route, else the form, else the query |
| `$req header name` | a header, in any letter case |
| `$req headers` | all of them, a dict with the names in lower case |
| `$req cookies ?name? ?default?` | cookies |
| `$req body` | the body: text, from UTF-8, for text, JSON, XML and forms; else bytes |
| `$req raw-body` | the body, always bytes |
| `$req multipart` | parts of a `multipart/form-data` body: a list of dicts `name`, `filename`, `type`, `data` |
| `$req bodyfile` | the file that holds a large body, else empty. Removed after the answer, unless you move it |
| `$req content-type`, `$req remote` | content type, address of the client |

Without a name, `params`, `query`, `form` and `cookies` return a dict.

Parameters come from the client and are decoded: do not use them as file
names without checking (`:name` can be `../x`).

## Response

`render` creates the response that the handler returns:

| Option | Body |
|---|---|
| `-text`, `-html`, `-json` | text, sent as UTF-8, and its content type |
| `-binary` | bytes |
| `-file` | a file: content type from the extension, `ETag`, `Last-Modified`, `Range` |
| `-stream` | a command called with `next` for each piece of bytes, until it returns an empty string. It is called with `abort` if the client leaves |
| `-status`, `-headers`, `-content-type` | 200, none and `text/plain` by default |

```tcl
tfast post /users {req {
  set resp [render -status 201 -json {{"id": 1}}]
  $resp header Location /users/1
  $resp cookie session abc -maxage 3600 -secure 1
  return $resp
}}

proc count {n} {
  yield
  for {set i 1} {$i <= $n} {incr i} {
    if {[yield "line $i\n"] eq "abort"} return
  }
  return ""
}

tfast get /count {req {
  coroutine ::count[incr ::counter] count 1000
  render -stream ::count$::counter
}}
```

Cookies are `HttpOnly`, `SameSite=Lax` and `Path=/` by default. The options
are `-maxage`, `-path`, `-domain`, `-secure`, `-httponly` and `-samesite`.

A handler can also return a list: `{text|html|json BODY ?-status N?
?-headers DICT?}` or `{STATUS ?BODY? ?CONTENT-TYPE? ?HEADERS?}`.

Text of 1 KB or more is compressed with gzip when the client accepts it. The
requests and responses created while a request is answered are destroyed
after it: do not keep them.

## Middlewares

A middleware before the action gets the request and returns it, to go on, or
a response, to stop there. One after the action gets the request and the
response, and returns a response.

```tcl
tfast get /account \
  {req { if {[$req cookies session] eq ""} { render -status 401 } else { set req } }} \
  {req { render -text account }} \
  {req resp { $resp header Cache-Control no-store; return $resp }}
```

The last handler with one argument is the action. The handlers with two
arguments run after it.

## Interceptors

They get the request and the response, and return a response.

```tcl
# errors below /api. The message is in the prop error
tfast recover /api {req resp {
  render -status 500 -json {{"error": true}}
}}

# every answer with a status
tfast 404 * {req resp {
  render -status 404 -html "<h1>not found</h1>"
}}
```

Without a `recover`, an error is a 500 that says only `Internal Server
Error`: the details go to the log.

## Namespaces

Middlewares and interceptors for a path and all below it. `/api` holds `/api`
and `/api/users`, not `/apix`; `*` holds everything; `/user/:id` holds any
user.

```tcl
tfast ns /api \
  -method post,put \
  -enter {req { return $req }} \
  -leave {req resp { return $resp }} \
  -status 404 {req resp { return $resp }} \
  -recover {req resp { return $resp }}
```

`-method` applies to `-enter` and `-leave`. Middlewares of the route run
before those of its namespaces.

Routes can be declared inside a namespace. Comments are not allowed in the
list:

```tcl
tfast ns /user {
  enter / {req { return $req }}
  leave / {req resp { return $resp }}
  recover / {req resp { return $resp }}
  401 / {req resp { return $resp }}

  get / {req { render -text list }}
  get /:id {req { render -text [$req params id] }}
  put,delete /:id {req { render }}
  websocket /events {event sock data {}}

  ns /photos {
    get / {req { render -text photos }}
  }
}
```

## Websockets

```tcl
tfast websocket /chat/:room {event sock data {
  switch $event {
    open   { ws_send $sock "welcome to [dict get $data params room]" }
    text   { ws_send $sock "echo: $data" }
    binary { ws_send $sock $data binary }
    close  { puts "$sock left" }
  }
}}
```

On `open` the data is a dict with `path`, `params`, `query`, `headers` and
`remote`. Then each `text` or `binary` event has a whole message.

- `ws_send sock data ?text|binary?` returns false if the connection is
  closed. It can be called at any time, from any handler of the same thread.
- `ws_close sock ?code? ?reason?`

The middlewares that run before a route also run before the upgrade: use
them for authentication. Browsers do not apply the same-origin policy to
websockets, so check `[$req header Origin]` there if you use cookies.

## Public files

```tcl
tfast register public dir ./assets
tfast register public extension .css,.js,.png
```

`GET /public/app.css` answers `./assets/app.css`. With several directories
the first that has the file answers; `index.html` answers for its directory.
Without `extension`, all are allowed. Files that start with a dot, and paths
or symbolic links that lead out of the directory, are a 404.

## CORS

```tcl
namespace import ::tfast::http::middleware::*

tfast ns * -method options \
  -enter [cors origin https://app.example methods GET,POST headers Content-Type max-age 3600]
tfast ns * -leave [cors_leave origin https://app.example]
```

`cors` answers the preflight requests, `cors_leave` adds the origin to the
answers of the routes. Both are needed.

## Filters

They run for every request, before and after the routes:

```tcl
tfast register filter proc my_enter
tfast register filter proc {enter my_enter leave my_leave recover my_recover}
tfast register filter instance $object
```

The procs, or the methods `enter`, `leave` and `recover` of the object, get
`req`, `req resp` and `req error_message`.

## Server

`tfast serve` answers until `tfast stop`, then returns.

| Option | Default | |
|---|---|---|
| `-host` | `localhost` | address to listen on. `0.0.0.0` for every IPv4 address, `*` for all |
| `-port` | `3000` | |
| `-workers` | `1` | threads |
| `-app` | the script started | script that the other workers read |
| `-log` | | access log, combined format. `-` for stdout |
| `-maxconn` | `10000` | connections at once. 503 above it |
| `-maxperip` | `1024` | connections from one address. `0` for no limit: use it behind a proxy |
| `-maxbody` | `67108864` | bytes of a request body. 413 above it |
| `-grace` | `10000` | ms that `stop` waits for answers under way |
| `-console` | `0` | `1`: `quit` on stdin stops the server |

**Workers.** Each worker is a thread with an interpreter of its own, that
reads the whole script again up to `tfast serve`. Global variables and
websockets belong to one worker: share data with `tsv` or a database. What
must run once (migrations, for example) goes in another script.

**Handlers block their worker.** Do not use `vwait` or `update` in a handler.

**First request.** tjit generates machine code on first use, which takes up
to half a second per worker. `JT_CONFIG="-background 1"` in the environment
avoids the wait.

**TLS.** Not supported: put a reverse proxy in front.

The server handles keep-alive, pipelining, chunked bodies, `Expect`, timeouts
for slow clients, conditional requests and ranges, and is strict with
malformed requests. Details and what is missing: [docs/server-backlog.md](docs/server-backlog.md).

## Other commands

- `tfast print -routes | -middlewares | -interceptors | -all`
- `tfast route match get /path`: a copy of the route, or an empty string.
  Destroy it after use
- `tfast cleanup`: remove routes, middlewares and interceptors
- `tfast help`

The log uses `logger`: `logger::setlevel warn` hides the line of each request.

## Tests

```
tclsh9.0 tests/all.tcl             # all
tclsh9.0 tests/all.tcl server      # one suite: server, tfast, http.router
```

## License

Apache 2.0. The server came from tjit (MIT): see `http/server.tcl`.
