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
  render -text "hello, [req params $req name]"
}}

tfast serve -port 3000
```


- [Install](#install)
- [Routes](#routes)
- [Request](#request)
- [Response](#response)
- [Middlewares](#middlewares)
- [Ready-made middlewares](#ready-made-middlewares)
- [Interceptors](#interceptors)
- [Namespaces](#namespaces)
- [Websockets](#websockets)
- [Public files](#public-files)
- [Filters](#filters)
- [Server](#server)
- [Performance](#performance)
- [Other commands](#other-commands)
- [Tests](#tests)

## Install

It needs Tcl 9, the Thread extension, tcllib (`logger`, `sha1` for
websockets, `json` for `json_body`) and
[tjit](https://github.com/mobilemindtech/tjit). With
[tclp](https://github.com/mobilemindtech/tclp), tjit comes from `tclp.yaml`.

```
make check                  # are tjit, Thread and tcllib there?
sudo make install           # in the Tcl's script directory (/usr/share/tcl9.0/tfast1.0)
make install PKGDIR=~/tcl/tfast1.0   # elsewhere (a directory on auto_path)
make uninstall
```

`TCLSH=tclsh9.1` installs for another Tcl, `DESTDIR` stages for packagers.
Without installing, `package require tfast` works when the folder is below
one of `auto_path`; `source /path/to/tfast.tcl` always does.

## Routes

```tcl
tfast get /path {req { render -text hello }}
tfast post /path {req { render -text [req body $req] }}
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
| `/user/:id` | one segment: `req params $req id` |
| `/user/:id([0-9]+)` | one segment that matches the whole regular expression. Write it inside braces |
| `/files/*` | the rest of the path: `req params $req *` |
| `*` | every path |

A route with exactly the path of the request wins; else the first registered
that matches. Letter case is ignored. A parameter that is not `:name` or
`:name(regexp)`, or a regular expression that does not compile, is an error
when the route is registered. Routes are kept in a tree of segments: finding
one does not depend on how many there are.

Without a route for the path the answer is 404; with one for other methods,
405 with `Allow`. `HEAD` is answered by the `GET` route, and `OPTIONS` by the
list of methods, unless they have routes of their own.

## Request

A request is a value: a typed record of
[tjit](https://github.com/mobilemindtech/tjit) (`::tfast::http::Request`),
which is also a dict. Read it with `req`, or with `dict get` where speed
matters (in a `tjit::proc` with an argument `req:::tfast::http::Request`,
`dict get` reads the field directly).

| Command | Result | Field |
|---|---|---|
| `req method $req`, `req path $req` | `GET`, `/user/1` (decoded, `..` resolved) | `method`, `path` |
| `req is $req post` | true for that method | |
| `req params $req ?name? ?default?` | parameters of the route | `params` |
| `req query $req ?name? ?default?` | query string | `query` |
| `req form $req ?name? ?default?` | fields of a urlencoded or multipart form | |
| `req files $req` | files of a multipart form: dicts `name`, `filename`, `type`, `data` | |
| `req param $req name ?default?` | from the route, else the form, else the query | |
| `req header $req name` | a header, in any letter case | |
| `req headers $req` | all of them, a dict with the names in lower case | `headers` |
| `req cookies $req ?name? ?default?` | cookies | |
| `req body $req` | the body: text, from UTF-8, for text, JSON, XML and forms; else bytes | `body` |
| `req raw $req` | the body, always bytes | `raw` |
| `req json $req` | the body parsed as JSON (a dict or a list); 400 if it is not JSON | |
| `req multipart $req` | parts of a `multipart/form-data` body | |
| `req bodyfile $req` | the file that holds a large body, else empty. Removed after the answer, unless you move it | `bodyfile` |
| `req content-type $req`, `req remote $req` | content type, address of the client | `ctype`, `remote` |
| `req route $req` | the path of the route that answers (`/user/:id`) | `route` |
| `req get $req key ?default?` | a value that a middleware left | `ctx` |
| `req set $req key value` | the request with that value | `ctx` |

Without a name, `params`, `query`, `form` and `cookies` return a dict.

`form`, `files`, `multipart` and `json` parse the body each time they are
called, unless `form_body` or `json_body` did it before; they refuse a body
larger than `-maxform` (413) and more than 1000 fields.

Parameters come from the client and are decoded: do not use them as file
names without checking (`:name` can be `../x`).

## Response

`render` makes the response that the handler returns, a record
(`::tfast::http::Response`, fields `status`, `headers`, `body`, `kind`,
`ctype`, `error`):

| Option | Body |
|---|---|
| `-text`, `-html`, `-json` | text, sent as UTF-8, and its content type |
| `-binary` | bytes |
| `-file` | a file: content type from the extension, `ETag`, `Last-Modified`, `Range` |
| `-stream` | a command called with `next` for each piece of bytes, until it returns an empty string. It is called with `abort` if the client leaves |
| `-status`, `-headers`, `-content-type` | 200, none and `text/plain` by default |
| `-cookie {name value ?options?}` | a `Set-Cookie`; can repeat |

`redirect url ?status?` answers 302 (or 301, 303, 307, 308) with `Location`.

A response is a value too: `resp` returns the changed one.

| Command | |
|---|---|
| `resp status $resp ?code?` | the status, or the response with another |
| `resp body $resp ?body?`, `resp content-type $resp ?type?` | the same |
| `resp header $resp name ?value?` | a header (any case), or the response with it replaced |
| `resp add $resp name value` | the response with one more header line |
| `resp vary $resp Vary Origin` | a token added to a list header, once |
| `resp cookie $resp name value ?options?` | the response with a cookie |
| `resp headers $resp`, `resp kind $resp`, `resp error $resp` | |

```tcl
tfast post /users {req {
  set resp [render -status 201 -json {{"id": 1}}]
  set resp [resp header $resp Location /users/1]
  resp cookie $resp session abc -maxage 3600 -secure 1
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

Text of 1 KB or more is compressed with gzip when the client accepts it.

## Middlewares

A middleware before the action gets the request and returns it (changed or
not), to go on, or a response, to stop there. One after the action gets the
request and the response, and returns a response.

```tcl
tfast get /account \
  {req { if {[req cookies $req session] eq ""} { render -status 401 } else { set req } }} \
  {req { render -text "account of [req get $req user]" }} \
  {req resp { resp header $resp Cache-Control no-store }}
```

The last handler with one argument is the action. The handlers with two
arguments run after it. Ready-made middlewares can come among them:
`tfast post /items [json_body] {req {...}}`.

`tfast use PATH ?-method METHODS? MIDDLEWARE ...` registers middlewares for
a namespace: ready-made ones, or handlers with one argument (before) or two
(after).

## Ready-made middlewares

```tcl
namespace import ::tfast::middleware::*

tfast use * [request_id] [security_headers] [cors origin https://app.example credentials 1]
tfast use /api [bearer_auth check check_token] [rate_limit limit 100 per 60]
tfast post /api/items [json_body required 1] {req {
  set item [req json $req]
  render -status 201 -json ...
}}
```

| Middleware | Does |
|---|---|
| `cors ?origin LIST? ?methods M? ?headers H? ?expose H? ?credentials 0\|1? ?max-age S?` | answers preflights (204) and adds the headers to the answers. `origin` is `*` or a list: the request's `Origin` is sent back when it is in it. `credentials 1` needs the list |
| `json_body ?required 0\|1? ?max BYTES?` | a JSON body into `req json` (ctx `json`); 400 if it is not JSON, 415 without JSON when required, 413 above max |
| `form_body ?max BYTES?` | a urlencoded or multipart form into `req form` and `req files` |
| `basic_auth ?users {USER PASSWORD ...}? ?check CMD? ?realm R?` | 401 without valid Basic credentials; `CMD user password` returns true to accept. The user goes to ctx `user` |
| `bearer_auth ?tokens {TOKEN USER ...}? ?check CMD? ?realm R?` | 401 without a valid bearer token; `CMD token` returns its user, or empty. ctx `user` and `token` |
| `security_headers ?frame F? ?referrer P? ?hsts S? ?csp P? ?coop P? ?nosniff B?` | `X-Frame-Options DENY`, `Referrer-Policy`, `Cross-Origin-Opener-Policy`, `X-Content-Type-Options: nosniff`, and HSTS and CSP if given, unless the answer sets them |
| `request_id ?header NAME?` | the client's `X-Request-Id` if it is plain, else a new one: in ctx `request_id` and in the answer |
| `body_limit MAX` | 413 above MAX bytes, for a route or a namespace |
| `rate_limit ?limit N? ?per S? ?key CMD? ?name NAME?` | 429 with `Retry-After` above N requests per S seconds from one client, counted across workers. `CMD req` returns what is counted (behind a proxy, its header) |
| `origin_check ?origins LIST?` | 403 to cross-site POST, PUT, PATCH, DELETE and websocket upgrades (`Origin` not allowed, `Sec-Fetch-Site: cross-site`); by default the origin of the `Host` |
| `etag` | a weak `ETag` for text answers with 200: the server answers 304 to `If-None-Match` |
| `csrf ?secret S? ?bind CMD? ?exempt GLOBS? ?skip CMD? ?cookie C? ?field F? ?header H? ?secure B? ?samesite S?` | 403 to POST, PUT, PATCH and DELETE without the token of the site's pages (see below) |

Passwords and tokens are compared in constant time. Send credentials only
over TLS (a proxy in front).

### CSRF

`csrf` asks writes for a token that only the site's pages have: in the field
`_csrf` of a form, or in the header `X-CSRF-Token` of a fetch. The token
also goes in a cookie (`csrf`, HttpOnly, SameSite=Lax), signed with the
secret: another site cannot send a token, nor set a cookie of its own (a
subdomain can set cookies of the domain).

```tcl
tfast use * [csrf secret $::env(CSRF_SECRET) bind ::app::session_id exempt {/hooks/*}]

tfast get /profile {req {
  render -html "<form method=post action=/profile>[csrf_field $req]...</form>"
}}
```

- `csrf_token $req` is the token, `csrf_field $req` the hidden input. The
  cookie goes with the answer when the page asked for the token and the
  request had no valid one: static files and APIs get no cookie.
- `secret`: the same in every process of the site; by default a random one,
  kept for the life of the process (shared by its workers).
- `bind CMD`: `CMD req` returns the session the token is tied to; a token of
  another session, or of before the login, is refused, and the next page
  has a new one.
- `exempt`: globs of paths without the check; `skip CMD`: `CMD req` true to
  skip (an API with a bearer token, which browsers do not send by
  themselves).
- `csrf_new secret ?bind?` makes a token (for tests).
- HMAC-SHA256 through OpenSSL's libcrypto (the FFI of tjit), about 30 µs a
  check; without it, tcllib's sha256 (about 1 ms).

`origin_check` and `csrf` go well together: `origin_check` stops what comes
from other origins, `csrf` also what has no `Origin` and what comes from
other subdomains.

A middleware is a dict `{enter HANDLER ?leave HANDLER? ?recover HANDLER?}`:
write your own the same way.

## Interceptors

They get the request and the response, and return a response.

```tcl
# errors below /api. The message: resp error $resp
tfast recover /api {req resp {
  render -status 500 -json {{"error": true}}
}}

# every answer with a status
tfast 404 * {req resp {
  render -status 404 -html "<h1>not found</h1>"
}}
```

Without a `recover`, an error is a 500 that says only `Internal Server
Error`: the details go to the log. An error raised with
`::tfast::http::status_error CODE` (a limit, bad JSON) is answered with
that status instead, without the recovers.

To know of every error (metrics, a report), with its stack, without changing
the answer: `::tfast::http::on_error CMD`, called as `CMD req message
options`, the options of `catch`. `on_error CMD -remove` takes it out.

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
list, and nothing in it is evaluated: register ready-made middlewares with
`tfast use /user [basic_auth ...]` outside it.

```tcl
tfast ns /user {
  enter / {req { return $req }}
  leave / {req resp { return $resp }}
  recover / {req resp { return $resp }}
  401 / {req resp { return $resp }}

  get / {req { render -text list }}
  get /:id {req { render -text [req params $req id] }}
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

On `open` the data is a dict with `path`, `params`, `query`, `headers`,
`remote` and `ctx` (what the middlewares left, as `req get`). Then each `text` or `binary` event has a whole message.

- `ws_send sock data ?text|binary?` returns false if the connection is
  closed. It can be called at any time, from any handler of the same thread.
- `ws_close sock ?code? ?reason?`

The middlewares that run before a route also run before the upgrade: use
them for authentication. Middlewares of this route alone go between the path
and the handler: `tfast websocket /chat ::auth {event sock data {...}}`. Browsers do not apply the same-origin policy to
websockets: with cookies, use `origin_check` there.

## Public files

```tcl
tfast register public dir ./assets
tfast register public extension .css,.js,.png
```

`GET /public/app.css` answers `./assets/app.css`. With several directories
the first that has the file answers; `index.html` answers for its directory.
Without `extension`, all are allowed. Files that start with a dot, and paths
or symbolic links that lead out of the directory, are a 404.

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
| `-maxform` | `8388608` | bytes of a body that `req form`, `files`, `multipart` and `json` parse. 413 above it |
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

## Performance

On one worker, a route that answers a parameter of the path: ~6,800
requests per second, the same with 2 or 500 routes (the server alone, with
a handler that does nothing, ~10,000). The request and the response are
records, and the dispatch, the router and `req` are compiled by tjit: in a
handler, `dict get $req ...` is the fastest way to read the request.

## Other commands

- `tfast print -routes | -middlewares | -interceptors | -all`
- `tfast route match get /path`: what answers, a dict (`path`, `methods`,
  `params`, `enter`, `leave`, `recovers`, `interceptors`...), or an empty
  string
- `tfast cleanup`: remove routes, middlewares and interceptors
- `tfast help`

The log uses `logger`: `logger::setlevel warn` hides the line of each request.

## Tests

```
tclsh9.0 tests/all.tcl             # all
tclsh9.0 tests/all.tcl server      # one suite: server, tfast, http.router
```

CI (`.github/workflows/tests.yml`) builds Tcl 9.0 and 9.1 from source,
tjit at the commit of `tclp.yaml`, and runs them with tcllib 2.0.

## License

Apache 2.0. The server came from tjit (MIT): see `http/server.tcl`.
