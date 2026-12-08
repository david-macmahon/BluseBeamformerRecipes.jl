# Channel used to notify per-node recipe stagers (see BluseRawWatch) that a
# new bfr5 file is complete and available at the published path.  The message
# is the full path of the bfr5 file.
const BFR5_CHANNEL = "bfr5_generated"

"""
    notify_bfr5!(redis, message)

Publish a `BFR5_CHANNEL` notification for a completed bfr5 file (see
`bfr5_message` for the message format) so that per-node recipe stagers can
copy it to local storage.  Failures are logged and swallowed: a missed
notification merely degrades stagers to their NFS fallback and must never
fail a scan.
"""
function notify_bfr5!(redis, path)
    try
        n = publish(redis, BFR5_CHANNEL, String(path))
        @debug "published bfr5 notification" path BFR5_CHANNEL subscribers=n
    catch err
        @warn "failed to publish $BFR5_CHANNEL notification for \"$path\"" err _module=nothing _file=nothing
    end
    nothing
end

"""
    bfr5_message(redis, path, subarray_name)

Build the message published on `BFR5_CHANNEL` for a completed bfr5 file:
the file's full `path`, followed — if the subarray's allocated hostinst list
(`coordinator:allocated_hosts:<subarray_name>`) is known and non-empty — by
a space and a comma-separated list of the *host* names (instance suffixes
stripped, deduplicated, sorted) that run seticore for the subarray.  Per-node
recipe stagers copy the file only on listed hosts; a message without a host
list means "stage everywhere", which is the conservative fallback when the
allocation list is missing.
"""
function bfr5_message(redis, path, subarray_name)
    hostinsts = lrange(redis, "coordinator:allocated_hosts:$subarray_name", 0, -1)
    isempty(hostinsts) && return String(path)
    hosts = sort!(unique(map(hi -> String(split(hi, '/')[1]), hostinsts)))
    isempty(hosts) && return String(path)
    return string(path, " ", join(hosts, ","))
end

"""
    targets2bfr(redis, message, outdir, telinfo_file)

Subscriber worker function for Redis `target-selector:targets` channel.  This
function requires extra parameters beyond what the Redis `subscribe()` callback
supports.  It is expected that `subscribe()` will be passed a helper function
that will call this function with suitable parameters.

Messages published to the `target-selector:targets` channel have the format:

    targets:<telescope_name>:<subarray_name>:<timestamp>

This entire message is also the name of a Redis key that contains a JSON encoded
list of targets.  For each subscribed message, it performs these steps:

1. Parses targets `message` to extract the various components.
2. Gets a GuppiRaw.Header object by calling `subarray2grh()`
3. Retrieves the targets from Redis using key `targets:<telescope_name>`
3. Creates a BeamformerRecipe object
4. Outputs that object to an HDF5 file in `outdir` using the filename
   `<telescope_name>-<subarray_name>-<timestamp>.bfr5`.
"""
function targets2bfr(redis, message, outdir,
    telinfo_file::AbstractString=joinpath(ENV["HOME"], "telinfo.yml"))
    try
        subarray_name = split(message*":::", ':')[3]
        grh = subarray2grh(redis, subarray_name)
        targets2bfr(grh, redis, message, outdir, telinfo_file)
    catch e
        e isa RecipeConsistencyError || rethrow()
        # Alert on every refusal (no dedupe) via the shared slack_proxy channel:
        slack_alert(redis, ":warning: refused to emit recipe for `$message`: $(e.msg)")
        rethrow()
    end
end

function targets2bfr(grh::GuppiRaw.Header, redis, message, outdir,
    telinfo_file::AbstractString=joinpath(ENV["HOME"], "telinfo.yml"))

    _, telescope_name, subarray_name, timestamp = split(message*":::", ':')

    if isempty(timestamp)
        @warn "got malformed message \"$message\"" _module=nothing _file=nothing
    elseif isempty(grh)
        @warn "no GUPPI RAW metadata found for subarray $subarray_name" _module=nothing _file=nothing
    else
        # Consistency check: the scan start time computed from the raw header
        # must agree with the timestamp embedded in the targets message (which
        # is independent of the per-node status hashes).  A large disagreement
        # indicates a stale header, which also mis-selects the cal solution.
        timing_keys = (:tbin, :piperblk, :pktstart, :synctime, :blocsize, :obsnchan)
        if all(k -> haskey(grh, k), timing_keys)
            check_scan_timestamp(starttime(grh), message)
        else
            @warn "raw header is missing timing fields, skipping " *
                  "scan-timestamp consistency check" _module=nothing _file=nothing
        end
        beam_names, beam_positions = gettargets(redis, message; limit=64)
        # Session-scoped cal interlock: resolve the session anchor (the time
        # this session's configure completed, learned from the alerts
        # channel), wait if needed for this session's telstate cal solution,
        # and refuse -- loudly, once per session -- if it never arrives.
        # Without a verifiable anchor, refuse rather than risk silently using
        # a previous session's cal solution.
        tstart = starttime(grh)
        session_start = session_start_for(redis, subarray_name)
        session_start === nothing &&
            refuse_unverified_session!(redis, subarray_name)
        session_cal_solution_key(redis, subarray_name, session_start, tstart)
        bfr = BeamformerRecipe(grh, beam_names, beam_positions; redis=redis,
                               telinfo_file=telinfo_file,
                               session_start=session_start)
        mkpath(outdir)
        h5name = joinpath(outdir, "$telescope_name-$subarray_name-$timestamp.bfr5")
        if ispath(h5name)
            @warn "refusing to overwrite existing path \"$h5name\"" _module=nothing _file=nothing
        else
            to_hdf5(h5name, bfr)
        end
        # Tell per-node recipe stagers the bfr5 is complete and available at
        # h5name, listing the hosts that should stage a copy (the message is
        # path-only when the allocation list is unavailable, meaning "stage
        # everywhere").  Published whether freshly written or pre-existing,
        # but only if the file exists.  Best effort: notify_bfr5! logs and
        # swallows any failure (stagers fall back to reading this file over
        # NFS).
        ispath(h5name) &&
            notify_bfr5!(redis, bfr5_message(redis, h5name, subarray_name))
    end
end

"""
Retrieves a JSON encoded targets list from `redis` using `key`, parses it, and
returns `beam_names` and `beam_positions` Arrays suitable for passing to
`BeamformerRecipe`.
"""
function gettargets(redis, key; limit=typemax(UInt))
    targets_json = get(redis, key)
    targets = YAML.load(targets_json)
    if length(targets) > limit
        targets = targets[1:limit]
    end
    beam_names = getindex.(targets, "source_id")
    beam_positions = permutedims(getindex.(targets, ["ra" "dec"]))
    beam_names, deg2rad.(beam_positions)
end

# This is a long running function.  It never returns until interrupted by
# Ctrl-C.  It is intended to be invoked from the command line by:
#
# julia --project=DIR -e 'using BluseBeamformerRecipes; run_targets_listener()' OUTDIR [TELINFO_FILE]
function run_targets_listener(args...)
    if isempty(args)
        args = ARGS
        if isempty(args)
            error("no directory given")
        end
    end
    outdir = args[1]
    telinfo_file = get(args, 2, joinpath(ENV["HOME"], "telinfo.yml"))

    redishost = get(ENV, "REDISHOST", "redishost")
    redis = Redis.RedisConnection(host=redishost)
    sub = open_subscription(redis)

    # Track session boundaries (configure completion) for the session-scoped
    # cal-solution interlock (see session_cal.jl).
    subscribe(sub, "alerts", message->begin
        try
            configure_handler(redis, message)
        catch err
            showerror(stderr, err, catch_backtrace())
        end
    end)
    @info "subscribed to alerts channel for session tracking"

    subscribe(sub, "target-selector:targets", message->begin
        @info "got message" message
        try
            # Pin the RAW header at receipt time: the status hashes read by
            # subarray2grh are overwritten by the next scan's PKTSTART, and
            # targets messages can arrive ~2 min after scan start, so reading
            # the header at processing time races the next scan (the
            # 2026-12-06 delta=120.2 s scan-start-mismatch refusals).  The
            # header must be captured now, not when processing gets around
            # to it.
            subname = split(message*":::", ':')[3]
            grh = subarray2grh(redis, subname)
            targets2bfr(grh, redis, message, outdir, telinfo_file)
        catch e
            showerror(stderr, e, catch_backtrace())
        end
    end)
    @info "subscribed to target-selector:targets"

    Base.exit_on_sigint(false)
    try
        while(true)
            sleep(1)
        end
    catch e
        e isa InterruptException || rethrow()
    finally
        disconnect(sub)
        disconnect(redis)
    end

    @info "done"
end
