# LocalWebApp.jl

A small web server for Julia tools whose interface is a web page on your own computer. It gives you
routes, JSON, files, and background jobs with progress and cancel. Only your own computer can reach it
unless you ask otherwise, and then a login token is required.

```julia
using LocalWebApp

app = App(static = "web")                       # folder with index.html
route!(app, "GET", "/api/hello/:name") do req, name
    Dict("text" => "Hello, $name")              # sent as JSON
end
server = serve(app; port = 8080)
open_browser(server.url)
wait(server)
```

Install: `pkg> add https://github.com/tysondanby/LocalWebApp.jl`

- [Guide](docs/GUIDE.md)
- [Changes](CHANGELOG.md)

It is meant for one person's tool on one computer, not for public web sites. MIT license: use it for
anything, including at work.
