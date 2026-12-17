# Who may talk to the server.
#
# A page on any web site can make the visitor's browser send requests to 127.0.0.1, so "only this
# computer" is not enough by itself:
#  - Host check: an attacker's domain that resolves to 127.0.0.1 (DNS rebinding) sends its own name.
#  - Origin / Sec-Fetch-Site check: another site's page posting here says where it comes from.
#  - Token: required as soon as other computers can connect.

const LOOPBACK = ("127.0.0.1", "localhost", "::1")

"A random login token (64 hexadecimal characters)."
new_token() = bytes2hex(rand(RandomDevice(), UInt8, 32))

# host name without port; lower case, no brackets
function _host_name(host::AbstractString)
    m = match(r"^(?:\[([0-9A-Fa-f:.]+)\]|([^:\[\]]+))(?::\d+)?$", strip(host))
    return m === nothing ? "" : lowercase(something(m[1], m[2]))
end

_request_host(req) = something(req.host, HTTP.header(req, "Host", ""))

function _same_site(req)
    site = lowercase(HTTP.header(req, "Sec-Fetch-Site", ""))
    if site in ("cross-site", "same-site")       # following a link to the page is fine, loading from a script is not
        return req.method == "GET" && lowercase(HTTP.header(req, "Sec-Fetch-Mode", "")) == "navigate"
    end
    origin = HTTP.header(req, "Origin", "")
    isempty(origin) && return true
    m = match(r"^https?://(.+)$", lowercase(origin))
    return m !== nothing && m[1] == lowercase(_request_host(req))
end

function _equal(a::AbstractString, b::AbstractString)      # constant time
    x, y = sha256(a), sha256(b)
    d = 0x00
    for i in eachindex(x)
        d |= x[i] ⊻ y[i]
    end
    return d == 0x00
end

_cookie_name(port) = "localwebapp_$port"
_cookie_value(token) = bytes2hex(sha256("LocalWebApp cookie:" * token))

function _logged_in(req, token, port)
    auth = HTTP.header(req, "Authorization", "")
    startswith(auth, "Bearer ") && return _equal(auth[8:end], token)
    for c in split(HTTP.header(req, "Cookie", ""), ';')
        kv = split(strip(c), '='; limit=2)
        length(kv) == 2 && kv[1] == _cookie_name(port) && return _equal(kv[2], _cookie_value(token))
    end
    return false
end

const SAFE_HEADERS = ["X-Content-Type-Options" => "nosniff", "X-Frame-Options" => "SAMEORIGIN",
                      "Referrer-Policy" => "same-origin"]

function _with_safe_headers(resp)
    for (k, v) in SAFE_HEADERS
        isempty(HTTP.header(resp, k, "")) && HTTP.setheader(resp, k => v)
    end
    return resp
end

function _guarded(app::App, token::Union{Nothing,String}, hosts, port::Ref{Int})
    return function (req::HTTP.Request)
        host = _host_name(_request_host(req))
        hosts === nothing || host in hosts ||
            return _with_safe_headers(error_response("this address is not allowed"; status=403))
        _same_site(req) || return _with_safe_headers(error_response("requests from other sites are not allowed"; status=403))
        if token !== nothing && !_logged_in(req, token, port[])
            given = try get(query(req), "token", "") catch; "" end
            if req.method == "GET" && !isempty(given) && _equal(given, token)
                cookie = "$(_cookie_name(port[]))=$(_cookie_value(token)); Path=/; HttpOnly; SameSite=Strict"
                path = "/" * lstrip(_raw_path(req), ['/', '\\'])
                return _with_safe_headers(HTTP.Response(303, ["Location" => path, "Set-Cookie" => cookie]))
            end
            return _with_safe_headers(error_response("log in with the address that contains the token"; status=401))
        end
        app.on_request === nothing || app.on_request(req)
        return _with_safe_headers(_respond(app, req, token === nothing))
    end
end

"""
A running server. `url` is the address to open. `close(server)` stops it, `wait(server)` blocks until
it stops.
"""
struct RunningServer
    server::Any
    url::String
    port::Int
end
Base.close(s::RunningServer) = close(s.server)
Base.wait(s::RunningServer) = wait(s.server)
Base.show(io::IO, s::RunningServer) = print(io, "LocalWebApp server on port ", s.port)

"""
    serve(app; port = 8080, try_ports = 1, host = "127.0.0.1", token = nothing, allowed_hosts = nothing)
        -> RunningServer

Start the app and return at once. `port = 0` takes any free port, and `try_ports = 20` tries that
many ports from `port` upward.

**Only this computer can connect by default.** Any other `host`, such as `"0.0.0.0"`, also needs a
`token` of at least 16 characters (see [`new_token`](@ref)). Open `server.url`, which contains it,
once per browser; scripts send `Authorization: Bearer <token>`. The connection is not encrypted, so
use this on a trusted network only. `allowed_hosts` limits the names the server may be addressed by.
"""
function serve(app::App; port::Integer=8080, try_ports::Integer=1, host::AbstractString="127.0.0.1",
               token::Union{Nothing,AbstractString}=nothing, allowed_hosts=nothing)
    if !(host in LOOPBACK) && token === nothing
        throw(ArgumentError("host \"$host\" lets other computers connect, so a token is required: serve(app; host, token = new_token())"))
    end
    token === nothing || length(token) >= 16 || throw(ArgumentError("the token must have at least 16 characters"))
    hosts = allowed_hosts !== nothing ? Set(lowercase.(string.(allowed_hosts))) : host in LOOPBACK ? Set(LOOPBACK) : nothing
    tok = token === nothing ? nothing : String(token)
    actual = Ref(Int(port))
    handler = _guarded(app, tok, hosts, actual)
    bind = host == "localhost" ? "127.0.0.1" : host
    server = nothing
    for p in port:(port == 0 ? 0 : port + max(1, try_ports) - 1)
        try
            server = HTTP.serve!(handler, bind, p; max_body_bytes=app.max_body_bytes)
            break
        catch err
            _address_in_use(err) && p < port + try_ports - 1 && continue
            rethrow()
        end
    end
    actual[] = HTTP.port(server)
    shown = bind == "0.0.0.0" ? string(something(_lan_address(), "127.0.0.1")) : bind == "::" ? "[::1]" : occursin(':', bind) ? "[$bind]" : bind
    url = "http://$shown:$(actual[])/" * (tok === nothing ? "" : "?token=$(HTTP.URIs.escapeuri(tok))")
    return RunningServer(server, url, actual[])
end

_address_in_use(err) = occursin(r"EADDRINUSE|in use"i, sprint(showerror, err))
_lan_address() = try getipaddr(IPv4) catch; nothing end

"Open `url` in the default browser. Returns `false` if that is not possible."
function open_browser(url::AbstractString)
    cmd = Sys.isapple() ? `open $url` : Sys.iswindows() ? `rundll32 url.dll,FileProtocolHandler $url` : `xdg-open $url`
    try
        run(pipeline(cmd; stdout=devnull, stderr=devnull); wait=false)
        return true
    catch
        return false
    end
end
