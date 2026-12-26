struct Route
    method::String
    parts::Vector{String}
    handler::Any
    max_body_bytes::Int
end

"""
    App(; static = nothing, index = "index.html", max_body_bytes = 64 * 2^20, on_request = nothing)

A web app: its routes plus an optional folder of `static` files, whose `index` is the start page.

- `max_body_bytes`: largest request accepted, for every route. `0` means no limit. A route can set a
  smaller one.
- `on_request(req)`: called for each accepted request, for example to note the time of last use.
"""
struct App
    routes::Vector{Route}
    static::Union{Nothing,String}
    index::String
    max_body_bytes::Int
    on_request::Any
end
function App(; static=nothing, index::AbstractString="index.html", max_body_bytes::Integer=64 * 2^20, on_request=nothing)
    static === nothing || isdir(static) || throw(ArgumentError("static folder not found: $static"))
    max_body_bytes >= 0 || throw(ArgumentError("max_body_bytes must be 0 (no limit) or more"))
    return App(Route[], static === nothing ? nothing : abspath(static), index, max_body_bytes, on_request)
end

"""
    route!(handler, app, method, path; max_body_bytes = app.max_body_bytes)

Call `handler` for requests to `path`. In the path, `:name` matches one part and a final `*name`
matches the rest; the matched text is passed to the handler after the request, in order. A `:name` never
contains `/` or `\\`, also not when they are sent percent-encoded:

    route!(app, "GET", "/api/runs/:id") do req, id
        json_response(Dict("id" => id))
    end

A handler returns an `HTTP.Response`, or any other value to be sent as JSON. Fixed paths are matched
before patterns. Parts made only of dots never match.
"""
function route!(handler, app::App, method::AbstractString, path::AbstractString;
                max_body_bytes::Integer=app.max_body_bytes)
    startswith(path, "/") || throw(ArgumentError("a route must start with \"/\": $path"))
    parts = String.(split(path[2:end], '/'))
    any(startswith("*"), parts[1:end-1]) && throw(ArgumentError("*name must be the last part: $path"))
    r = Route(uppercase(method), parts, handler, max_body_bytes)
    any(q -> q.method == r.method && q.parts == r.parts, app.routes) && throw(ArgumentError("route added twice: $method $path"))
    push!(app.routes, r)
    sort!(app.routes; by=q -> [p[1:min(1, end)] == "*" ? 2 : p[1:min(1, end)] == ":" ? 1 : 0 for p in q.parts])
    return app
end

# matched pieces, or nothing
function _match(route::Route, parts)
    rest = !isempty(route.parts) && startswith(route.parts[end], "*")
    n = length(route.parts)
    (rest ? length(parts) >= n : length(parts) == n) || return nothing
    found = String[]
    for (i, p) in enumerate(route.parts)
        if startswith(p, "*")
            tail = join(parts[i:end], '/')          # an encoded slash must not smuggle ".." past the check
            any(_bad_part, split(tail, ('/', '\\'))) && return nothing
            push!(found, tail)
        elseif startswith(p, ":")
            (_bad_part(parts[i]) || occursin(r"[/\\]", parts[i])) && return nothing     # sent encoded, as %2F or %5C
            push!(found, parts[i])
        elseif p != parts[i]
            return nothing
        end
    end
    return found
end
_bad_part(p) = isempty(p) || all(==('.'), p) || occursin('\0', p)

# The part of the address before "?", still encoded. "//host/x" is a path here, not another host.
_raw_path(req) = startswith(req.target, "/") ? String(split(req.target, '?'; limit=2)[1]) : HTTP.URI(req.target).path
_path_parts(req) = String.(HTTP.URIs.unescapeuri.(split(_raw_path(req), '/')[2:end]))

function _respond(app::App, req::HTTP.Request, show_errors::Bool)
    path = ""
    try
        parts = try
            _path_parts(req)
        catch
            return error_response("bad address")
        end
        path = "/" * join(parts, '/')
        for route in app.routes
            route.method == req.method || continue
            found = _match(route, parts)
            found === nothing && continue
            limit = route.max_body_bytes
            limit > 0 && length(body_bytes(req)) > limit && return error_response("the request is too large"; status=413)
            out = route.handler(req, found...)
            return out isa HTTP.Response ? out : json_response(out)
        end
        if app.static !== nothing && req.method == "GET"
            file = safe_file(app.static, path == "/" ? app.index : path[2:end])
            file === nothing || return file_response(file, req; headers=["Cache-Control" => "no-cache"])
        end
        return error_response("not found"; status=404)
    catch err
        err isa RequestError && return error_response(err.message; status=err.status)
        @error "request failed" method = req.method path exception = (err, catch_backtrace())
        return error_response(show_errors ? sprint(showerror, err) : "internal error"; status=500)
    end
end
