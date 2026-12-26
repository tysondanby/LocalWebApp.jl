"""
    RequestError(message; status = 400)

Throw this in a handler to answer with `{"error": message}` and the given HTTP status.
"""
struct RequestError <: Exception
    message::String
    status::Int
end
RequestError(message; status::Integer=400) = RequestError(string(message), status)
Base.showerror(io::IO, e::RequestError) = print(io, e.message)

"""
    json_response(data; status = 200, headers = [])

`data` as JSON. `NaN` and `Inf` are not valid JSON and throw; replace them with `nothing` first.
"""
json_response(data; status::Integer=200, headers=Pair{String,String}[]) =
    HTTP.Response(status, ["Content-Type" => "application/json"; headers], JSON.json(data))

"`{\"error\": message}` with status 400, or the `status` you give."
error_response(message; status::Integer=400) = json_response(Dict("error" => string(message)); status)

"Plain text, or another `content_type`."
text_response(text; status::Integer=200, content_type="text/plain; charset=utf-8", headers=Pair{String,String}[]) =
    HTTP.Response(status, ["Content-Type" => content_type; headers], text)

"Raw bytes of a request body."
body_bytes(req::HTTP.Request) = req.body isa HTTP.EmptyBody ? UInt8[] : Vector{UInt8}(req.body)

"""
    json_body(req) -> Dict{String,Any}

The request body as a JSON object; an empty body gives an empty `Dict`. Anything else that is not a
JSON object is answered with status 400.
"""
function json_body(req::HTTP.Request)
    text = String(body_bytes(req))
    isempty(strip(text)) && return Dict{String,Any}()
    data = try
        JSON.parse(text; dicttype=Dict{String,Any})
    catch
        throw(RequestError("the request body is not valid JSON"))
    end
    data isa Dict || throw(RequestError("the request body must be a JSON object"))
    return data
end

"URL query (`?name=x`) as a `Dict` of strings."
function query(req::HTTP.Request)
    i = findfirst('?', req.target)
    return i === nothing ? Dict{String,String}() : HTTP.queryparams(req.target[i+1:end])
end

const MIME_TYPES = Dict(
    ".html" => "text/html; charset=utf-8", ".js" => "application/javascript", ".mjs" => "application/javascript",
    ".css" => "text/css", ".svg" => "image/svg+xml", ".png" => "image/png", ".jpg" => "image/jpeg",
    ".jpeg" => "image/jpeg", ".gif" => "image/gif", ".ico" => "image/x-icon", ".json" => "application/json",
    ".txt" => "text/plain", ".csv" => "text/csv", ".pdf" => "application/pdf", ".zip" => "application/zip",
    ".wav" => "audio/wav", ".mp4" => "video/mp4", ".webm" => "video/webm", ".woff2" => "font/woff2",
    ".wasm" => "application/wasm", ".stl" => "model/stl", ".step" => "application/step")

"""
    safe_file(root, name) -> path or nothing

The existing file `name` inside `root`, or `nothing`. Refuses `..`, absolute names, hidden files
(starting with a dot) and links that lead outside `root`. Use it for every file name that comes from
a request.
"""
function safe_file(root::AbstractString, name::AbstractString)
    (isempty(name) || any(c -> c == '\0' || c == '\\' || c == ':', name)) && return nothing
    parts = split(name, '/')
    any(p -> isempty(p) || startswith(p, "."), parts) && return nothing
    path = joinpath(root, parts...)
    isfile(path) || return nothing
    base, real = realpath(root), realpath(path)
    return startswith(real, joinpath(base, "")) ? real : nothing
end

"""
    file_response(path, req; content_type = nothing, download = nothing, headers = [],
                  stream_above = 8 * 2^20)

Send a file. The type comes from the extension unless given. Byte ranges are supported, so audio and
video can be skipped through. `download = "name.csv"` makes the browser save it under that name.

A reply of more than `stream_above` bytes is read while it is sent instead of being held in memory; its
`body` is then an `HTTP.CallbackBody`, which can be sent once.
"""
function file_response(path::AbstractString, req::HTTP.Request; content_type=nothing, download=nothing,
                       headers=Pair{String,String}[], stream_above::Integer=8 * 2^20)
    isfile(path) || return error_response("no such file"; status=404)
    type = content_type === nothing ? get(MIME_TYPES, lowercase(splitext(path)[2]), "application/octet-stream") : content_type
    out = ["Content-Type" => type, "Accept-Ranges" => "bytes"]
    if download !== nothing
        push!(out, "Content-Disposition" => "attachment; filename=\"$(replace(download, r"[^A-Za-z0-9_\-. ]" => "_"))\"")
    end
    append!(out, headers)
    n = filesize(path)
    m = match(r"^bytes=(\d*)-(\d*)$", HTTP.header(req, "Range", ""))
    (m === nothing || isempty(m[1]) && isempty(m[2])) &&
        return n > stream_above ? _streamed(200, out, path, 0, n) : HTTP.Response(200, out, read(path))
    first, last = tryparse(Int, m[1]), tryparse(Int, m[2])
    a = first === nothing ? max(0, n - something(last, 0)) : first
    z = first === nothing || last === nothing ? n - 1 : min(last, n - 1)
    a <= z || return HTTP.Response(416, ["Content-Range" => "bytes */$n"])
    head = [out; "Content-Range" => "bytes $a-$z/$n"]
    z - a + 1 > stream_above && return _streamed(206, head, path, a, z - a + 1)
    data = open(io -> (seek(io, a); read(io, z - a + 1)), path)
    return HTTP.Response(206, head, data)
end

# `count` bytes of a file from `offset`, read in the pieces the server asks for
function _streamed(status, headers, path, offset, count)
    io = open(path)
    seek(io, offset)
    left = Ref(Int(count))
    read_piece = function (dst)
        got = readbytes!(io, dst, min(length(dst), left[]))
        left[] -= got
        return got
    end
    return HTTP.Response(status, HTTP.CallbackBody(read_piece, () -> close(io)); headers, content_length=count)
end
