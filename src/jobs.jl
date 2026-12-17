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
    JobStore(; max_running = 1, keep = 20)

Holds an app's jobs. At most `max_running` run at once, and the `keep` most recent finished jobs are
remembered.
"""
struct JobStore
    jobs::Vector{Job}
    max_running::Int
    keep::Int
    lock::ReentrantLock
end
JobStore(; max_running::Integer=1, keep::Integer=20) = JobStore(Job[], max_running, keep, ReentrantLock())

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
        finished = findall(j -> j.status !== :running, store.jobs)
        deleteat!(store.jobs, finished[1:max(0, length(finished) - store.keep + 1)])
        push!(store.jobs, job)
    end
    Threads.@spawn _run_job(f, job)
    return job
end

function _run_job(f, job)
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

"""
    job_status(store, id) -> Dict

`id`, `name`, `status`, `progress`, `message`, `log`, `error` and `seconds`, ready to send as JSON.
"""
function job_status(store::JobStore, id)
    job = _find(store, id)
    return lock(job.lock) do
        Dict("id" => job.id, "name" => job.name, "status" => string(job.status), "progress" => job.progress,
             "message" => job.message, "log" => copy(job.log), "error" => job.error,
             "seconds" => (isnan(job.finished) ? time() : job.finished) - job.started)
    end
end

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

Add `GET prefix/:id` (status) and `POST prefix/:id/cancel`.
"""
function add_job_routes!(app::App, store::JobStore; prefix::AbstractString="/api/jobs")
    route!((req, id) -> job_status(store, id), app, "GET", "$prefix/:id")
    route!((req, id) -> (cancel_job!(store, id); job_status(store, id)), app, "POST", "$prefix/:id/cancel")
    return app
end
