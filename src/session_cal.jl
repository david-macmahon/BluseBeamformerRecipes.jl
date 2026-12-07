# Session-scoped cal-solution availability tracking.
#
# Background: telstate cal solutions are published per session (usually one,
# near the start of the session), and can arrive minutes after configure.
# `cal_solution_key(redis, subarray, tstart+65)` selects the newest solution
# at or before a scan-based cutoff, which silently selects the *previous*
# session's solution whenever the current session's solution has not arrived
# yet -- exactly the class of stale-cal failure that the 2026-11-24 incident
# exposed (a 62-antenna recipe emitted for a 55-antenna session).  On top of
# that, occasional sessions have no cal solution at all, in which case running
# with the previous session's calibration is not acceptable.
#
# The functions below implement a session-scoped interlock: a cal solution is
# only accepted if its embedded timestamp is not older than the time the
# session's configure completed (learned from the katportal `conf_complete`
# messages published on the redis `alerts` channel).  If no session-scoped
# solution is available, the first scan of the session waits (bounded), then
# the session is latched as cal-less: subsequent scans refuse immediately,
# a single Slack alert marks the transition, and the latch clears
# automatically if the solution arrives later.  The anchor is persisted in
# redis (bounded by a TTL) so that a generator restart mid-session does not
# lose the session context; a restored anchor is validated against the
# subarray's *current* antenna list before use.

using Dates

"""
    RecipeUnavailableError

Exception thrown when a recipe cannot be produced because required ancillary
data is not available (as opposed to `RecipeConsistencyError`, which indicates
contradictory data).  `run_targets_listener` logs this like any other error
but does not Slack-alert it, because the functions that throw it alert exactly
once at the transition into the unavailable state.
"""
struct RecipeUnavailableError <: Exception
    msg::String
end

Base.showerror(io::IO, e::RecipeUnavailableError) =
    print(io, "RecipeUnavailableError: ", e.msg)

"How long to wait for a session's cal solution before latching the session as cal-less (s)."
const DEFAULT_CAL_WAIT_S = 120.0

"Poll interval while waiting for a session's cal solution (s)."
const DEFAULT_CAL_POLL_S = 10.0

"TTL for the persisted session anchor in redis (s)."
const SESSION_KEY_TTL_S = 24 * 3600

"Redis key prefix for persisted session anchors."
const SESSION_KEY_PREFIX = "bfr5_generator:session:"

mutable struct SessionState
    # Unix time at which this session's `conf_complete` alert was received.
    start::Float64
    # Fingerprint of `$subarray:antennas` at configure time (used to validate
    # a restored anchor against the current configuration).
    antennas::Vector{String}
    # Latched: this session has no cal solution (so far).  Recipes are
    # withheld, but the latch clears automatically if the solution arrives.
    no_cal::Bool
    # The no-cal transition has been Slack-alerted (alert only once).
    no_cal_reported::Bool
    # Number of scans withheld while latched (reported on recovery).
    no_cal_scans::Int
end

# Subarray => session state.  Only accessed from the subscription callback
# task (messages are processed sequentially), so no locking is required.
const SESSION_STATES = Dict{String,SessionState}()

# Subarrays for which the "cannot verify session scope" alert was published.
# Cleared when a configure alert for the subarray arrives.
const UNVERIFIED_ALERTED = Set{String}()

"Empty the in-memory session state (mainly for testing)."
function clear_session_state!()
    empty!(SESSION_STATES)
    empty!(UNVERIFIED_ALERTED)
    return
end

"""
    parse_alert(message) -> Union{Tuple{String,Symbol},Nothing}

Parse a message from the redis `alerts` channel (published by the katportal
server).  Returns `(subarray, :configure)` for `conf_complete:<subarray>`
messages and `nothing` for anything else.  Note: katportal publishes nothing
on deconfigure, so sessions are delimited by consecutive `conf_complete`
messages.
"""
function parse_alert(message::AbstractString)
    m = match(r"^conf_complete:(\S+)$", strip(message))
    m === nothing ? nothing : (String(m[1]), :configure)
end

"""
    configure_handler(redis, message)

`alerts`-channel callback.  On `conf_complete:<subarray>`, record the configure
completion time and a fingerprint of the subarray's current antenna list as
the new session anchor, clearing any state left over from the previous
session.  The anchor is also persisted (best effort) in redis under
`$(SESSION_KEY_PREFIX)<subarray>` with a TTL, so that a generator restart
mid-session can restore the session context (see `restore_session_state`).
Non-configure messages are ignored.
"""
function configure_handler(redis, message)
    parsed = parse_alert(message)
    parsed === nothing && return
    subarray, = parsed
    start = time()
    antennas = String.(lrange(redis, "$subarray:antennas", 0, -1))
    SESSION_STATES[subarray] = SessionState(start, antennas, false, false, 0)
    pop!(UNVERIFIED_ALERTED, subarray, nothing)
    @info "recorded session configure" subarray start antennas=length(antennas)
    # Best-effort persistence: failure to persist is non-fatal because a
    # generator without a session anchor refuses conservatively rather than
    # risking stale cal.
    try
        hmset(redis, SESSION_KEY_PREFIX * subarray, Dict(
            "start" => string(start),
            "antennas" => join(antennas, ","),
            "recorded" => timestring()))
        expire(redis, SESSION_KEY_PREFIX * subarray, SESSION_KEY_TTL_S)
    catch err
        @warn "could not persist session anchor for $subarray" err _module=nothing _file=nothing
    end
    return
end

"""
    restore_session_state(redis, subarray) -> Union{Float64,Nothing}

Attempt to restore the session anchor for `subarray` from redis after a
generator restart.  The anchor is trusted only if the stored antenna
fingerprint matches the subarray's *current* antenna list: a mismatch means
the subarray was reconfigured while the generator was down and the stored
anchor describes a dead session.  A missing/unparseable anchor or any error
also yields `nothing` (the caller then refuses conservatively).  Note that a
reconfiguration with an identical antenna set cannot be detected this way; a
warning is emitted whenever an anchor is adopted.  Never throws.
"""
function restore_session_state(redis, subarray)
    try
        stored = hgetall(redis, SESSION_KEY_PREFIX * subarray)
        isempty(stored) && return nothing
        haskey(stored, "start") || return nothing
        start = tryparse(Float64, stored["start"])
        start === nothing && return nothing
        stored_ants = split(String(get(stored, "antennas", "")), ",";
                            keepempty=false)
        current = String.(lrange(redis, "$subarray:antennas", 0, -1))
        if !isempty(current) && Set(current) != Set(stored_ants)
            @warn "session anchor for $subarray predates a configuration " *
                  "change, discarding it" _module=nothing _file=nothing
            return nothing
        end
        @warn "restored session anchor for $subarray recorded at " *
              "$(get(stored, "recorded", "?")); if the subarray was " *
              "reconfigured with the same antennas since then, this anchor " *
              "is stale" _module=nothing _file=nothing
        return start
    catch err
        @warn "could not restore session anchor for $subarray" err _module=nothing _file=nothing
        return nothing
    end
end

"""
    session_start_for(redis, subarray) -> Union{Float64,Nothing}

Return the unix time at which the current session of `subarray` completed
configure, or `nothing` if it cannot be determined.  The in-memory state
(recorded by `configure_handler`) is preferred; failing that, a persisted
anchor is restored and cached.
"""
function session_start_for(redis, subarray)
    state = get(SESSION_STATES, subarray, nothing)
    state !== nothing && return state.start
    start = restore_session_state(redis, subarray)
    if start !== nothing
        antennas = String.(lrange(redis, "$subarray:antennas", 0, -1))
        SESSION_STATES[subarray] = SessionState(start, antennas, false, false, 0)
    end
    return start
end

"""
    cal_ts(calkey) -> Union{Float64,Nothing}

Extract the unix time embedded in a cal-solution index key of the form
`<subarray>:cal_solutions:<YYYYMMDDTHHMMSSZ>`, or `nothing` if the key does
not end with a parseable timestamp.
"""
function cal_ts(calkey::AbstractString)
    m = match(r"(\d{8}T\d{6})Z$", calkey)
    m === nothing ? nothing :
        datetime2unix(DateTime(m[1], dateformat"yyyymmddTHHMMSSZ"))
end

"""
    check_cal_session(calkey, session_start)

Check that the cal solution selected for a scan belongs to the current
session, i.e. that its embedded timestamp is not older than the time the
session's configure completed.  Throws `RecipeConsistencyError` otherwise.
Unparseable keys are treated as not session-scoped (conservative).
"""
function check_cal_session(calkey, session_start)
    ts = cal_ts(calkey)
    (ts !== nothing && ts >= session_start) && return
    throw(RecipeConsistencyError(
        "cal solution $calkey does not belong to the current session " *
        "(configured at unixtime $session_start); refusing to use a " *
        "previous session's calibration"))
end

"""
    find_session_cal(redis, subarray, session_start, tstart) -> Union{String,Nothing}

Non-blocking attempt to select a session-scoped cal solution: returns the key
that `cal_solution_key(redis, subarray, tstart+65)` would select if that key
belongs to the current session, or `nothing` if there is nothing selectable
yet or the selectable solution predates the session.
"""
function find_session_cal(redis, subarray, session_start, tstart)
    local calkey
    try
        calkey = cal_solution_key(redis, subarray, tstart + 65)
    catch err
        err isa RecipeConsistencyError || rethrow()
        # Nothing selectable at all yet: treat as "not yet available".
        return nothing
    end
    ts = cal_ts(calkey)
    (ts !== nothing && ts >= session_start) ? calkey : nothing
end

"""
    session_cal_solution_key(redis, subarray, session_start, tstart;
                             wait_s=DEFAULT_CAL_WAIT_S,
                             poll_s=DEFAULT_CAL_POLL_S) -> String

Select the cal solution key for a scan of `subarray`, requiring it to belong
to the current session (see `find_session_cal`).  Telstate cal solutions can
arrive minutes after configure, so if no session-scoped solution is
selectable yet, poll every `poll_s` seconds for up to `wait_s` seconds.
On timeout the session is latched cal-less: a single Slack alert marks the
transition and subsequent calls for the same session return immediately
without waiting or re-alerting.  The latch clears automatically (with an
informational alert) as soon as a session-scoped solution appears.

Note: the wait runs inside the single-threaded subscription callback, so it
briefly delays processing of subsequently queued messages; this is bounded by
`wait_s` and only ever happens to scans of a cal-less session.
"""
function session_cal_solution_key(redis, subarray, session_start, tstart;
                                  wait_s=DEFAULT_CAL_WAIT_S,
                                  poll_s=DEFAULT_CAL_POLL_S)
    state = get(SESSION_STATES, subarray, nothing)
    # Fast path out of a latched cal-less session, with a cheap non-blocking
    # probe so that a late-arriving solution still recovers the session.
    if state !== nothing && state.no_cal
        calkey = find_session_cal(redis, subarray, session_start, tstart)
        calkey === nothing || (recover_session!(redis, state, subarray);
                               return calkey)
        state.no_cal_scans += 1
        throw(RecipeUnavailableError(
            "no cal solution for the session of $subarray (configured at " *
            "unixtime $session_start); session is latched cal-less and " *
            "$(state.no_cal_scans) scan$(state.no_cal_scans == 1 ? "" : "s") " *
            "have been withheld so far"))
    end
    deadline = time() + wait_s
    while true
        calkey = find_session_cal(redis, subarray, session_start, tstart)
        calkey !== nothing && return calkey
        time() >= deadline && break
        sleep(poll_s)
    end
    # Latch the session and alert exactly once at the transition.
    if state === nothing
        state = SessionState(session_start, String[], false, false, 0)
        SESSION_STATES[subarray] = state
    end
    state.no_cal = true
    state.no_cal_scans = 1
    if !state.no_cal_reported
        state.no_cal_reported = true
        slack_alert(redis,
            ":rotating_light: no telstate cal solution for the session of " *
            "`$subarray` (configure completed " *
            "$(Libc.strftime("%Y-%m-%d %H:%M:%S %Z", session_start))) after " *
            "$(Int(ceil(wait_s))) s -- recipes withheld until it arrives")
    end
    throw(RecipeUnavailableError(
        "no cal solution for the session of $subarray (configured at " *
        "unixtime $session_start) after $(Int(ceil(wait_s))) s; refusing to " *
        "emit recipes rather than use a previous session's calibration"))
end

"Clear the no-cal latch of `state` and report the recovery."
function recover_session!(redis, state::SessionState, subarray)
    state.no_cal = false
    n = state.no_cal_scans
    state.no_cal_scans = 0
    slack_alert(redis,
        ":white_check_mark: telstate cal solution for the session of " *
        "`$subarray` arrived after $n scan$(n == 1 ? "" : "s") " *
        "withheld -- resuming recipe generation")
    @info "session cal recovered" subarray withheld=n
    return
end

"""
    refuse_unverified_session!(redis, subarray)

Refuse to emit a recipe because the session scope cannot be verified: no
`conf_complete` alert has been seen since generator start and no valid
persisted anchor could be restored.  Alerts once per subarray (until the next
configure alert arrives) and throws `RecipeUnavailableError`.  Without a
session anchor there is no way to distinguish this session's cal solution
from a previous session's, so recipes are withheld rather than risk stale
calibration.
"""
function refuse_unverified_session!(redis, subarray)
    first = subarray ∉ UNVERIFIED_ALERTED
    push!(UNVERIFIED_ALERTED, subarray)
    if first
        slack_alert(redis,
            ":warning: no configure seen for `$subarray` since generator " *
            "start and no persisted session anchor -- withholding recipes " *
            "rather than risk using a previous session's cal solution")
    end
    throw(RecipeUnavailableError(
        "cannot verify the session scope of $subarray: no configure seen " *
        "since generator start and no persisted session anchor"))
end
