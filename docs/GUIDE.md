# LocalWebApp guide

The examples on this page are run by the tests.

## A first app

```julia
using LocalWebApp

app = App(static = ".")                      # folder with index.html

route!(app, "GET", "/api/square") do req
    x = tryparse(Float64, get(query(req), "x", ""))
    x === nothing && throw(RequestError("x must be a number"))
    Dict("x" => x, "y" => x^2)               # sent as JSON
end
```

A handler returns an `HTTP.Response`, or any other value to be sent as JSON. Throw `RequestError` for
a problem the user can fix; the page receives `{"error": "..."}` with status 400. Other errors are
logged and answered with status 500.

Parts of the address can be variable. `:name` matches one part and a final `*name` the rest:

| Route | Request | Handler receives |
|---|---|---|
| `"/api/run/:id"` | `/api/run/12` | `req, "12"` |
| `"/files/:id/*file"` | `/files/12/plots/a.png` | `req, "12", "plots/a.png"` |

A `:name` part never contains `/` or `\`, also when the request sends them percent-encoded.

## Long work

Run anything slower than a second as a job, and start Julia with `-t auto` so the page keeps
responding.

```julia
jobs = JobStore(max_running = 1)
add_job_routes!(app, jobs)                   # GET /api/jobs, /api/jobs/:id[?since=n], POST .../:id/cancel

route!(app, "POST", "/api/solve") do req
    job = start_job!(jobs; name = "solve") do job
        total = 0
        for i in 1:10
            progress!(job, i / 10, "step $i")     # also stops here if the job was cancelled
            total += i
        end
        total
    end
    Dict("job" => job.id)
end

route!((req, id) -> Dict("sum" => job_result(jobs, id)), app, "GET", "/api/solve/:id")
```

`JobStore(dir = "results")` also saves finished jobs there, so their results survive a restart.
`list_jobs(jobs)` gives every job without its log.

## Starting

```julia
server = serve(app; port = 8080, try_ports = 20)     # next free port if 8080 is taken
server.url
```

Then `open_browser(server.url)`, and `wait(server)` to keep a script running. `close(server)` stops it.

## Files

| Function | Use |
|---|---|
| `file_response(path, req)` | send a file; supports skipping through audio and video; large files are read while sent |
| `file_response(path, req; download = "name.csv")` | have the browser save it |
| `safe_file(folder, name)` | turn a name **from a request** into a path, or `nothing` if it is not inside `folder` |

Never join a name from a request to a path yourself; use `safe_file`.

## Reading a request

| Function | Gives |
|---|---|
| `query(req)` | the `?a=1` part, as strings |
| `json_body(req)` | the JSON object sent by the page |
| `body_bytes(req)` | raw bytes, such as an uploaded file |

Requests above 64 MiB are refused. Change it with `App(max_body_bytes = ...)`, where `0` means no
limit, or set a smaller limit on one route with `route!(...; max_body_bytes = ...)`.

## Security

| Protection | Detail |
|---|---|
| Only this computer | Listens on 127.0.0.1 |
| Other web sites | Refuses requests addressed to another host name, or sent by a page from another site |
| Files | Nothing outside the folder, no hidden files, no links leading out |
| Other programs on this computer | **Not protected.** Any program you run can use the server |

**Letting other computers in** must be asked for, and needs a login token:

    server = serve(app; host = "0.0.0.0", token = new_token())
    println(server.url)        # contains the token; open it once in each browser

Scripts send the header `Authorization: Bearer <token>`. The connection is not encrypted, so do this
only on a network you trust, never on the open internet.

Do not let a `GET` request change anything. Browsers can be made to send those by other sites.
