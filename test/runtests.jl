using LocalWebApp, Test, HTTP, JSON, Sockets

get_(url, h=[]; kw...) = HTTP.get(url, h; status_exception=false, redirect=false, retry=false, kw...)
post(url, body="", h=[]) = HTTP.post(url, h, body; status_exception=false, redirect=false, retry=false)
parsed(r) = JSON.parse(String(r.body))

# send exact bytes, so nothing in the client can clean the request up
function raw(port, text; upto="\r\n")
    s = connect(IPv4("127.0.0.1"), port)
    write(s, replace(text, "\n" => "\r\n"))
    t = Timer(_ -> close(s), 10)
    out = try readuntil(s, upto; keep=true) catch; "" end
    close(t); close(s)
    return out
end
status_of(line) = (m = match(r"^HTTP/1.1 (\d+)", line); m === nothing ? 0 : parse(Int, m[1]))

dir = mktempdir()
static = mkpath(joinpath(dir, "static"))
write(joinpath(static, "index.html"), "<h1>start</h1>")
write(joinpath(static, "app.js"), "1")
write(joinpath(static, ".hidden"), "x")
write(joinpath(dir, "secret.txt"), "secret")
write(joinpath(mkpath(joinpath(dir, "static-other")), "secret.txt"), "secret")
symlink(joinpath(dir, "secret.txt"), joinpath(static, "link.txt"))
write(joinpath(static, "data.bin"), UInt8.(0:99))

seen = Ref(0)
app = App(; static, max_body_bytes=2000, on_request=_ -> seen[] += 1)
route!(req -> Dict("q" => query(req)), app, "GET", "/api/echo")
route!(req -> json_body(req), app, "POST", "/api/echo")
route!(req -> "small", app, "POST", "/api/small"; max_body_bytes=10)
route!((req, id) -> Dict("id" => id), app, "GET", "/api/run/:id")
route!(req -> Dict("id" => "fixed"), app, "GET", "/api/run/latest")
route!((req, id, file) -> (f = safe_file(static, file); f === nothing ? error_response("no such file"; status=404) : file_response(f, req)),
       app, "GET", "/files/:id/*file")
route!(req -> error("boom"), app, "GET", "/api/crash")
route!(req -> throw(RequestError("no"; status=409)), app, "GET", "/api/refuse")
route!(r -> file_response(joinpath(static, "big.bin"), r; stream_above=1000), app, "GET", "/api/big")
jobs = JobStore(; max_running=1, keep=2)
add_job_routes!(app, jobs)

@testset "LocalWebApp" begin
server = serve(app; port=0)
base = "http://127.0.0.1:$(server.port)"

@testset "routes" begin
    @test parsed(get_("$base/api/echo?a=1&b=x%20y"))["q"] == Dict("a" => "1", "b" => "x y")
    @test parsed(post("$base/api/echo", "{\"k\":[1,2]}")) == Dict("k" => [1, 2])
    @test parsed(post("$base/api/echo")) == Dict()
    for bad in ("{nope", "[1]")
        r = post("$base/api/echo", bad)
        @test r.status == 400 && haskey(parsed(r), "error")
    end
    @test parsed(get_("$base/api/run/7%20b"))["id"] == "7 b"
    @test parsed(get_("$base/api/run/latest"))["id"] == "fixed"
    @test get_("$base/api/run/").status == 404
    @test get_("$base/api/none").status == 404
    @test post("$base/api/run/7").status == 404
    # an encoded slash or backslash cannot put a path into `:name`, nor ".." into `*name`
    for p in ("/api/run/..%2F..%2Fsecret", "/api/run/a%2Fb", "/api/run/a%5Cb", "/files/1/%2e%2e%2fsecret.txt",
              "/files/1/a%5C..%5Cb")
        @test get_("$base$p").status == 404
    end
    r = get_("$base/api/crash")
    @test r.status == 500 && parsed(r)["error"] == "boom"
    r = get_("$base/api/refuse")
    @test r.status == 409 && parsed(r) == Dict("error" => "no")
    @test_throws ArgumentError route!(identity, app, "GET", "/api/crash")
    @test_throws ArgumentError route!(identity, app, "GET", "nope")
    @test_throws ArgumentError route!(identity, app, "GET", "/*a/b")
    @test seen[] > 10
end

@testset "files" begin
    r = get_("$base/")
    @test String(r.body) == "<h1>start</h1>" && startswith(HTTP.header(r, "Content-Type"), "text/html")
    @test HTTP.header(get_("$base/app.js"), "Content-Type") == "application/javascript"
    @test HTTP.header(r, "X-Content-Type-Options") == "nosniff"
    @test get_("$base/files/1/data.bin").body == 0:99
    r = get_("$base/data.bin", ["Range" => "bytes=10-19"])
    @test r.status == 206 && r.body == 10:19 && HTTP.header(r, "Content-Range") == "bytes 10-19/100"
    @test get_("$base/data.bin", ["Range" => "bytes=90-"]).body == 90:99
    @test get_("$base/data.bin", ["Range" => "bytes=-5"]).body == 95:99
    @test get_("$base/data.bin", ["Range" => "bytes=200-"]).status == 416
    @test get_("$base/data.bin", ["Range" => "bytes=99999999999999999999999-"]).status in (200, 206, 416)
    r = file_response(joinpath(static, "app.js"), HTTP.Request("GET", "/"); download="a\"\r\nX: b.js")
    @test HTTP.header(r, "Content-Disposition") == "attachment; filename=\"a___X_ b.js\""
end

@testset "no file outside the folder" begin
    for p in ("/../secret.txt", "/..%2fsecret.txt", "/%2e%2e/secret.txt", "/%2e%2e%2fsecret.txt", "/..%5csecret.txt", "/a/../../secret.txt",
              "//$(dir)/secret.txt", "/%2f$(dir[2:end])/secret.txt", "/../static-other/secret.txt", "/link.txt", "/.hidden", "/app.js%00", "/%ff",
              "/%zz", "/files/1/../../secret.txt", "/files/1/%2e%2e/secret.txt", "/files/1/%2e%2e%2fsecret.txt", "/files/1/link.txt")
        line = raw(server.port, "GET $p HTTP/1.1\nHost: 127.0.0.1\nConnection: close\n\n")
        @test status_of(line) in (400, 404)
    end
    @test safe_file(static, "app.js") == realpath(joinpath(static, "app.js"))
    for n in ("", "../secret.txt", "/etc/passwd", "link.txt", "a\0b", "C:x", "..\\x", "x/..", ".hidden")
        @test safe_file(static, n) === nothing
    end
end

@testset "size limits" begin
    @test post("$base/api/echo", "{\"a\":\"$("x"^1500)\"}").status == 200
    @test post("$base/api/echo", "{\"a\":\"$("x"^3000)\"}").status == 413
    @test post("$base/api/small", "x"^9).status == 200
    @test post("$base/api/small", "x"^11).status == 413
end

@testset "requests caused by other web sites" begin
    ask(host; extra="", method="GET", path="/api/echo") =
        status_of(raw(server.port, "$method $path HTTP/1.1\nHost: $host\n$(extra)Content-Length: 0\nConnection: close\n\n"))
    for h in ("127.0.0.1:$(server.port)", "localhost:$(server.port)", "LOCALHOST", "[::1]:9")
        @test ask(h) == 200
    end
    for h in ("evil.example", "evil.example:$(server.port)", "127.0.0.1.evil.example", "localhost.evil.example", "evil@127.0.0.1", "", "0.0.0.0", "a:b:c")
        @test ask(h) in (400, 403)
    end
    @test status_of(raw(server.port, "GET /api/echo HTTP/1.1\nConnection: close\n\n")) in (400, 403)
    me = "127.0.0.1:$(server.port)"
    @test ask(me; method="POST", extra="Origin: http://$me\n") == 200
    @test ask(me; method="POST", extra="Origin: http://evil.example\n") == 403
    @test ask(me; method="POST", extra="Origin: http://127.0.0.1:1\n") == 403
    @test ask(me; method="POST", extra="Origin: null\n") == 403
    @test ask(me; method="POST", extra="Sec-Fetch-Site: cross-site\n") == 403
    @test ask(me; extra="Sec-Fetch-Site: same-site\nSec-Fetch-Mode: no-cors\n") == 403
    @test ask(me; path="/", extra="Sec-Fetch-Site: cross-site\nSec-Fetch-Mode: navigate\n") == 200
    @test ask(me; extra="Sec-Fetch-Site: same-origin\nSec-Fetch-Mode: cors\n") == 200
end

@testset "jobs" begin
    gate = Channel{Nothing}(1)
    job = start_job!(jobs; name="work") do j
        progress!(j, 0.5, "half")
        log!(j, "line ", 1)
        take!(gate)
        42
    end
    url = "$base/api/jobs/$(job.id)"
    @test timedwait(() -> parsed(get_(url))["progress"] == 0.5 && parsed(get_(url))["log"] == ["line 1"], 10) == :ok
    st = parsed(get_(url))
    @test st["status"] == "running" && st["message"] == "half"
    @test_throws RequestError start_job!(identity, jobs)
    @test_throws RequestError job_result(jobs, job.id)
    put!(gate, nothing)
    @test timedwait(() -> parsed(get_(url))["status"] == "done", 10) == :ok
    @test parsed(get_(url))["progress"] == 1 && job_result(jobs, job.id) == 42

    job = start_job!(jobs) do j
        while true
            check_cancelled(j)
            sleep(0.01)
        end
    end
    @test post("$base/api/jobs/$(job.id)/cancel").status == 200
    @test timedwait(() -> job_status(jobs, job.id)["status"] == "cancelled", 10) == :ok
    bad = @test_logs (:error,) match_mode = :any begin
        j = start_job!(_ -> error("broke"), jobs)
        timedwait(() -> job_status(jobs, j.id)["status"] == "error", 10)
        j
    end
    @test job_status(jobs, bad.id)["error"] == "broke"
    last = start_job!(_ -> 1, jobs)
    @test length(jobs.jobs) <= 3
    @test get_("$base/api/jobs/nope").status == 404
end

@testset "job list and new log lines" begin
    job = start_job!(j -> (log!(j, "a"); log!(j, "b"); 7), jobs; name="logged")
    @test timedwait(() -> job_status(jobs, job.id)["status"] == "done", 10) == :ok
    url = "$base/api/jobs/$(job.id)"
    st = parsed(get_("$url?since=1"))
    @test st["log"] == ["b"] && st["log_length"] == 2
    @test parsed(get_("$url?since=9"))["log"] == [] && parsed(get_("$url?since=x"))["log"] == ["a", "b"]
    all_ = parsed(get_("$base/api/jobs"))
    @test length(all_) == length(jobs.jobs) && all_[end]["name"] == "logged" && !haskey(all_[end], "log")
end

@testset "saved results" begin
    folder = mktempdir()
    write(joinpath(folder, "notes.json"), "{}")                  # not a job: left alone
    store = JobStore(; dir=folder, keep=2)
    done(j) = timedwait(() -> job_status(store, j.id)["status"] != "running", 10)
    a = start_job!(j -> (log!(j, "hi"); Dict("y" => 2.5)), store; name="a"); done(a)
    b = start_job!(_ -> NaN, store; name="b"); done(b)
    again = JobStore(; dir=folder, keep=2)
    @test job_result(again, a.id) == Dict("y" => 2.5)
    @test job_status(again, a.id)["log"] == ["hi"]
    @test job_status(again, b.id)["status"] == "error"           # NaN is not JSON
    c = start_job!(_ -> 1, again; name="c")
    @test timedwait(() -> job_status(again, c.id)["status"] == "done", 10) == :ok
    @test sort(readdir(folder)) == sort(["notes.json", b.id * ".json", c.id * ".json"])
end

@testset "large files are streamed" begin
    big = joinpath(static, "big.bin")
    data = UInt8[i % 251 for i in 1:3_000_000]
    write(big, data)
    req = HTTP.Request("GET", "/")
    @test file_response(big, req; stream_above=1000).body isa HTTP.CallbackBody
    r = get_("$base/api/big")
    @test r.status == 200 && r.body == data && HTTP.header(r, "Content-Length") == "3000000"
    r = get_("$base/api/big", ["Range" => "bytes=1000-1999999"])
    @test r.status == 206 && r.body == data[1001:2_000_000]
    rm(big)
end

close(server)
@test_throws Exception HTTP.get("$base/"; retry=false, connect_timeout=2)

@testset "network access needs a token" begin
    @test_throws ArgumentError serve(app; host="0.0.0.0", port=0)
    @test_throws ArgumentError serve(app; host="0.0.0.0", port=0, token="short")
    @test_throws ArgumentError serve(app; host="::", port=0)
    token = new_token()
    @test length(token) == 64 && token != new_token()
    s = serve(app; host="0.0.0.0", port=0, token)
    b = "http://127.0.0.1:$(s.port)"
    @test occursin("?token=$token", s.url)
    for r in (get_("$b/"), get_("$b/api/echo"), get_("$b/?token=wrong"), get_("$b/", ["Authorization" => "Bearer wrong"]),
              get_("$b/", ["Cookie" => "localwebapp_$(s.port)=$token"]), post("$b/api/echo?token=$token"))
        @test r.status == 401
    end
    @test get_("$b/api/echo", ["Authorization" => "Bearer $token"]).status == 200
    r = get_("$b/?token=$token")
    @test r.status == 303 && HTTP.header(r, "Location") == "/"
    cookie = HTTP.header(r, "Set-Cookie")
    @test occursin("HttpOnly", cookie) && occursin("SameSite=Strict", cookie) && !occursin(token, cookie)
    login = String(split(cookie, ';')[1])
    @test get_("$b/api/echo", ["Cookie" => "other=1; $login"]).status == 200
    @test post("$b/api/echo", "", ["Cookie" => login, "Origin" => "http://evil.example"]).status == 403
    reply = raw(s.port, "GET //evil.example/?token=$token HTTP/1.1\nHost: 127.0.0.1\nConnection: close\n\n"; upto="\r\n\r\n")
    @test startswith(reply, "HTTP/1.1 303") && occursin(r"location: /evil\.example/\r\n"i, reply)     # stays on this server
    r = get_("$b/api/crash", ["Authorization" => "Bearer $token"])
    @test r.status == 500 && parsed(r)["error"] == "internal error"
    close(s)
    s = serve(app; host="0.0.0.0", port=0, token, allowed_hosts=["tool.lan"])
    @test get_("http://127.0.0.1:$(s.port)/", ["Authorization" => "Bearer $token"]).status == 403
    close(s)
end

@testset "ports" begin
    a = serve(app; port=0)
    @test_throws Exception serve(app; port=a.port)
    b = serve(app; port=a.port, try_ports=20)
    @test a.port < b.port <= a.port + 19
    close(a); close(b)
end

@testset "guide examples" begin
    # run every Julia block of the guide as one script
    blocks = [m[1] for m in eachmatch(r"```julia\n(.*?)```"s, read(joinpath(pkgdir(LocalWebApp), "docs", "GUIDE.md"), String))]
    m = Module(:Guide)
    cd(static) do
        include_string(m, join(blocks, "\n"))
        s = Core.eval(m, :server)
        @test parsed(get_("http://127.0.0.1:$(s.port)/api/square?x=3"))["y"] == 9
        id = parsed(post("http://127.0.0.1:$(s.port)/api/solve"))["job"]
        @test timedwait(() -> parsed(get_("http://127.0.0.1:$(s.port)/api/jobs/$id"))["status"] == "done", 20) == :ok
        @test parsed(get_("http://127.0.0.1:$(s.port)/api/solve/$id"))["sum"] == 55
        close(s)
    end
end
end
