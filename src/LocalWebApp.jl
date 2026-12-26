"""
    LocalWebApp

A small web server for desktop tools whose interface is a web page: routes, JSON and file responses,
static files and background jobs. Only this computer can reach it unless you give a login token.
"""
module LocalWebApp

using HTTP, JSON, Random, SHA, Sockets

include("responses.jl")
include("app.jl")
include("security.jl")
include("jobs.jl")

export App, route!, serve, new_token, open_browser
export RequestError, json_response, error_response, text_response, file_response, safe_file
export json_body, body_bytes, query
export JobStore, Job, start_job!, progress!, log!, check_cancelled, cancel_job!, job_status, job_result, list_jobs
export add_job_routes!

end
