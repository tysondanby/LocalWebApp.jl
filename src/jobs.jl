"""
Long-running work started from a web page. Inside the job's function, report with
[`progress!`](@ref) and [`log!`](@ref), and call [`check_cancelled`](@ref) often.
"""
mutable struct Job
    id::String
    name::String
    status::Symbol              # :running, :done, :cancelled or :error
    progress::Float64           # 0 to 1
    message::String
    log::Vector{String}
    error::String
    result::Any
    @atomic cancelled::Bool
    started::Float64
    finished::Float64
    lock::ReentrantLock
end

struct JobCancelled <: Exception end

"""
    JobStore(; max_running = 1, keep = 20, dir = nothing)

Holds an app's jobs. At most `max_running` run at once, and the `keep` most recent finished jobs are
remembered.

With `dir`, finished jobs are also saved there as `<id>.json` and read back when the program starts
again. A result read back is what JSON holds: dictionaries with string keys, arrays, numbers and text.
A result that JSON cannot hold, such as one with `NaN`, is not saved. Jobs running when the program
stops are lost.
"""
struct JobStore
    jobs::Vector{Job}
    max_running::Int
    keep::Int
    lock::ReentrantLock
    dir::Union{Nothing,String}
end
function JobStore(; max_running::Integer=1, keep::Integer=20, dir=nothing)
    store = JobStore(Job[], max_running, keep, ReentrantLock(), dir === nothing ? nothing : mkpath(abspath(dir)))
    store.dir === nothing || _load!(store)
    return store
end

const _SAVED_NAME = r"^[0-9a-f]{16}\.json$"
_saved_path(store, job) = joinpath(store.dir, job.id * ".json")

function _load!(store)
    for name in readdir(store.dir)
        occursin(_SAVED_NAME, name) || continue
        try
            d = JSON.parsefile(joinpath(store.dir, name); dicttype=Dict{String,Any})
            saved = d["result_saved"]
            status, text = Symbol(d["status"]), String(d["error"])
            saved || ((status, text) = (:error, "the result could not be saved and was lost at restart"))
            push!(store.jobs, Job(name[1:end-5], d["name"], status, d["progress"], d["message"], String.(d["log"]), text,
                                  d["result"], false, d["started"], d["finished"], ReentrantLock()))
        catch err
            @warn "saved job not read" file = name exception = err
        end
    end
    sort!(store.jobs; by=j -> j.finished)
    _forget!(store, store.keep)
    return nothing
end

# drop the oldest finished jobs until at most `keep` remain
function _forget!(store, keep)
    finished = findall(j -> j.status !== :running, store.jobs)
    old = finished[1:max(0, length(finished) - keep)]
    store.dir === nothing || foreach(i -> rm(_saved_path(store, store.jobs[i]); force=true), old)
    deleteat!(store.jobs, old)
    return nothing
end

function _save(store, job, status, result, text)
    record(value, saved) = JSON.json(Dict("name" => job.name, "status" => string(status),
        "progress" => status === :done ? 1.0 : job.progress, "message" => job.message, "log" => job.log,
        "error" => text, "result" => value, "result_saved" => saved, "started" => job.started, "finished" => job.finished))
    try
        data = try
            record(result, true)
        catch
            @warn "job result cannot be saved as JSON" job.name
            record(nothing, false)
        end
        tmp = _saved_path(store, job) * ".tmp"
        write(tmp, data)
        mv(tmp, _saved_path(store, job); force=true)
    catch err
        @error "job not saved" job.name exception = err
    end
    return nothing
end

"""
    start_job!(f, store; name = "job") -> Job

Run `f(job)` on another thread; its return value becomes the result. Throws a
[`RequestError`](@ref) with status 409 if too many jobs are running. Start Julia with `-t auto`, or
the page stops responding while a job computes.
"""
function start_job!(f, store::JobStore; name::AbstractString="job")
    job = Job(bytes2hex(rand(RandomDevice(), UInt8, 8)), name, :running, 0.0, "", String[], "", nothing, false, time(), NaN, ReentrantLock())
    lock(store.lock) do
        count(j -> j.status === :running, store.jobs) < store.max_running ||
            throw(RequestError("a job is already running; wait for it or cancel it"; status=409))
        _forget!(store, store.keep - 1)
        push!(store.jobs, job)
    end
    Threads.@spawn _run_job(f, store, job)
    return job
end

function _run_job(f, store, job)
    status, result, text = :done, nothing, ""
    try
        result = f(job)
    catch err
        if err isa JobCancelled
            status = :cancelled
        else
            status, text = :error, sprint(showerror, err)
            @error "job failed" job.name exception = (err, catch_backtrace())
        end
    end
    lock(job.lock) do
        job.result, job.error, job.finished = result, text, time()
        # saved before the status changes, so a job seen as finished is already on disk
        store.dir === nothing || _save(store, job, status, result, text)
        status === :done && (job.progress = 1.0)
        job.status = status
    end
    return nothing
end

"Report how far the job is (0 to 1), with an optional short message. Also stops a cancelled job."
function progress!(job::Job, fraction::Real, message=nothing)
    check_cancelled(job)
    lock(job.lock) do
        job.progress = clamp(Float64(fraction), 0.0, 1.0)
        message === nothing || (job.message = string(message))
    end
    return nothing
end

"Add a line to the job's log."
log!(job::Job, parts...) = (lock(() -> push!(job.log, string(parts...)), job.lock); nothing)

"Stop here if someone asked to cancel the job."
check_cancelled(job::Job) = (@atomic job.cancelled) ? throw(JobCancelled()) : nothing

function _find(store::JobStore, id)
    return lock(store.lock) do
        i = findfirst(j -> j.id == id, store.jobs)
        i === nothing ? throw(RequestError("unknown job"; status=404)) : store.jobs[i]
    end
end

"""
    cancel_job!(store, id)

Ask a job to stop. It stops at its next [`check_cancelled`](@ref) or [`progress!`](@ref).
"""
cancel_job!(store::JobStore, id) = (job = _find(store, id); @atomic job.cancelled = true; nothing)

_seconds(job) = (isnan(job.finished) ? time() : job.finished) - job.started
_summary(job) = lock(job.lock) do
    Dict{String,Any}("id" => job.id, "name" => job.name, "status" => string(job.status), "progress" => job.progress,
                     "message" => job.message, "error" => job.error, "seconds" => _seconds(job))
end

"""
    job_status(store, id; since = 0) -> Dict

`id`, `name`, `status`, `progress`, `message`, `log`, `log_length`, `error` and `seconds`, ready to send
as JSON. `since` leaves out that many log lines: pass the last `log_length` to get only the new ones.
"""
function job_status(store::JobStore, id; since::Integer=0)
    job = _find(store, id)
    return lock(job.lock) do
        out = _summary(job)
        out["log"] = job.log[clamp(since, 0, length(job.log))+1:end]
        out["log_length"] = length(job.log)
        out
    end
end

"""
    list_jobs(store) -> Vector{Dict}

Every remembered job, oldest first, without logs or results.
"""
list_jobs(store::JobStore) = lock(() -> map(_summary, store.jobs), store.lock)

"The value the job's function returned. A job that has not finished is answered with status 409."
function job_result(store::JobStore, id)
    job = _find(store, id)
    return lock(job.lock) do
        job.status === :done || throw(RequestError("the job is $(job.status)"; status=409))
        job.result
    end
end

"""
    add_job_routes!(app, store; prefix = "/api/jobs")

Add `GET prefix` (every job), `GET prefix/:id` (status; `?since=n` for log lines after the first `n`) and
`POST prefix/:id/cancel`.
"""
function add_job_routes!(app::App, store::JobStore; prefix::AbstractString="/api/jobs")
    route!(req -> list_jobs(store), app, "GET", String(prefix))
    route!((req, id) -> job_status(store, id; since=something(tryparse(Int, get(query(req), "since", "0")), 0)),
           app, "GET", "$prefix/:id")
    route!((req, id) -> (cancel_job!(store, id); job_status(store, id)), app, "POST", "$prefix/:id/cancel")
    return app
end
