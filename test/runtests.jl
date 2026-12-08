using BluseBeamformerRecipes
using BluseBeamformerRecipes: RecipeConsistencyError, RecipeUnavailableError,
    check_nants, check_antenna_names, assert_nants_consensus, subarray_nants,
    check_scan_timestamp, value_histogram, slack_alert, targets2bfr,
    subarray2grh, cal_solution_key, cal_solution, SLACK_CHANNEL,
    SLACK_PROXY_CHANNEL, parse_alert, configure_handler,
    restore_session_state, session_start_for, session_cal_solution_key,
    check_cal_session, cal_ts, SessionState, clear_session_state!,
    SESSION_KEY_PREFIX, SESSION_STATES, UNVERIFIED_ALERTED,
    refuse_unverified_session!, BFR5_CHANNEL, notify_bfr5!, bfr5_message
using Redis
using Test
using Dates

# Minimal in-memory redis substitute implementing just the subset of the
# Redis.jl API used by the consistency checks: hget, hgetall, lrange,
# zrevrangebyscore and publish.
mutable struct FakeRedis
    hashes::Dict{String,Dict{String,String}}
    lists::Dict{String,Vector{String}}
    zsets::Dict{String,Vector{Pair{Float64,String}}}
    published::Vector{Tuple{String,String}}
    expirations::Vector{Tuple{String,Int}}
end
FakeRedis() = FakeRedis(Dict(), Dict(), Dict(), Tuple{String,String}[],
                        Tuple{String,Int}[])

function Redis.hget(fr::FakeRedis, key, field)
    h = get(fr.hashes, String(key), nothing)
    h === nothing ? nothing : get(h, String(field), nothing)
end

function Redis.hgetall(fr::FakeRedis, key)
    h = get(fr.hashes, String(key), nothing)
    h === nothing ? Dict{AbstractString,AbstractString}() :
                    Dict{AbstractString,AbstractString}(h)
end

function Redis.lrange(fr::FakeRedis, key, start, stop)
    v = get(fr.lists, String(key), String[])
    n = length(v)
    n == 0 && return String[]
    s = start == 0 ? 1 : (start < 0 ? n + start + 1 : start + 1)
    e = stop == -1 ? n : (stop < 0 ? n + stop + 1 : stop + 1)
    (s < 1 || s > n || e < s) ? String[] : v[clamp(s,1,n):clamp(e,1,n)]
end

function Redis.zrevrangebyscore(fr::FakeRedis, key, maxscore, minscore, opts...)
    members = get(fr.zsets, String(key), Pair{Float64,String}[])
    sel = [p.second for p in members if minscore <= p.first <= maxscore]
    sort!(sel, rev=true)
    offset, count = 0, length(sel)
    for i in 1:3:length(opts)
        if opts[i] == "limit"
            offset = Int(opts[i+1])
            count = Int(opts[i+2])
        end
    end
    offset >= length(sel) && return String[]
    sel[offset+1 : min(offset + count, length(sel))]
end

function Redis.publish(fr::FakeRedis, channel, message)
    push!(fr.published, (String(channel), String(message)))
    length(fr.published)
end

Redis.hset(fr::FakeRedis, key, field, value) =
    (d = get!(fr.hashes, String(key), Dict{String,String}());
     d[String(field)] = String(value); true)

Redis.hmset(fr::FakeRedis, key, value) =
    (fr.hashes[String(key)] =
         Dict{String,String}(String(k) => String(v) for (k, v) in value); true)

Redis.expire(fr::FakeRedis, key, seconds) =
    (push!(fr.expirations, (String(key), Int(seconds))); true)

# Stub whose publish always fails, for testing notification failure handling:
struct BrokenRedis end

Redis.publish(::BrokenRedis, channel, message) = error("redis down")

# Helper: set the status hash NANTS value for a hostinst
function set_status!(fr, hostinst, fields)
    fr.hashes["bluse://$hostinst/status"] = Dict{String,String}(fields)
end

@testset "BluseBeamformerRecipes consistency checks" begin

    @testset "value_histogram" begin
        @test value_histogram(Dict(55 => 30, 62 => 34)) == "55 (n=30), 62 (n=34)"
        @test value_histogram(Dict(59 => 1)) == "59 (n=1)"
    end

    @testset "check_nants (Layer A)" begin
        calkey = "array_1:cal_solutions:20261124T022624Z"
        # Agreement (as in healthy sessions) passes:
        @test check_nants(62, 62, calkey) === nothing
        @test check_nants(55, 55, calkey) === nothing
        # Mismatch (raw header 55 vs recipe from 62-ant cal, the 2026-11-24
        # failure mode) throws:
        err = try
            check_nants(55, 62, calkey)
            nothing
        catch e
            e
        end
        @test err isa RecipeConsistencyError
        @test occursin("55", err.msg) && occursin("62", err.msg)
        @test occursin(calkey, err.msg)
    end

    @testset "check_antenna_names (Layer B)" begin
        # Identical sets pass:
        @test check_antenna_names("array_1", ["m000", "m001"],
                                  ["m001", "m000"]) === nothing
        # Different sets with same cardinality throw (name-level check):
        err = try
            check_antenna_names("array_1", ["m000", "m001"], ["m000", "m002"])
            nothing
        catch e
            e
        end
        @test err isa RecipeConsistencyError
        @test occursin("m001", err.msg) && occursin("m002", err.msg)
        # Different cardinality throws:
        @test_throws RecipeConsistencyError check_antenna_names(
            "array_1", ["m$i" for i in 0:61], ["m$i" for i in 0:54])
        # Empty antenna list (missing redis key) skips the check:
        @test check_antenna_names("array_1", ["m000"], String[]) === nothing
    end

    @testset "assert_nants_consensus (Layer C)" begin
        # Unanimity and single/empty inputs pass:
        @test assert_nants_consensus(Dict("blpn64/0" => 62), "array_1") === nothing
        @test assert_nants_consensus(Dict{String,Int}(), "array_1") === nothing
        @test assert_nants_consensus(
            Dict(h => 62 for h in ["blpn64/0", "blpn66/1"]), "array_1") === nothing
        # Disagreement throws with a terse summary:
        err = try
            assert_nants_consensus(
                Dict("blpn64/0" => 62, "blpn66/0" => 62, "blpn68/0" => 55),
                "array_1")
            nothing
        catch e
            e
        end
        @test err isa RecipeConsistencyError
        @test occursin("NANTS disagreement", err.msg)
        @test occursin("62 (n=2)", err.msg) && occursin("55 (n=1)", err.msg)
    end

    @testset "subarray_nants" begin
        fr = FakeRedis()
        set_status!(fr, "blpn64/0", Dict("NANTS" => "62"))
        set_status!(fr, "blpn66/0", Dict("NANTS" => " 62 "))
        set_status!(fr, "blpn68/0", Dict("NANTS" => "bogus"))
        set_status!(fr, "blpn70/0", Dict("DWELL" => "0"))  # no NANTS field
        m = subarray_nants(fr, ["blpn64/0", "blpn66/0", "blpn68/0", "blpn70/0",
                                "blpn72/0"])
        @test m == Dict("blpn64/0" => 62, "blpn66/0" => 62)
    end

    @testset "check_scan_timestamp (Layer D)" begin
        # 2026-11-24 02:26:24Z, the first scan of the bad session:
        msg = "targets:MeerKAT:array_1:20261124T022624Z"
        ts = datetime2unix(DateTime(2026, 11, 24, 2, 26, 24))
        # Minimal-but-valid header via the status-hash route, chosen so that
        # secs_per_pktidx = tbin * ntime / piperblk = 1e-6 * 8192 / 8192 is
        # exactly 1e-6 s (8192 = 2^13, so the float ops are exact):
        function mkgrh(pktstart)
            fr = FakeRedis()
            fr.lists["coordinator:allocated_hosts:array_1"] = ["blpn64/0"]
            set_status!(fr, "blpn64/0", Dict(
                "NANTS" => "62",
                "SYNCTIME" => "1790000000",
                "PKTSTART" => string(pktstart),
                "TBIN" => "1e-6",
                "BLOCSIZE" => "1048576",
                "OBSNCHAN" => "64",
                "PIPERBLK" => "8192",
            ))
            subarray2grh(fr, "array_1")
        end
        synctime = 1790000000.0
        spe = 1e-6
        pkt(start) = round(Int, (start - synctime) / spe)
        # Fresh header (~0.8 s fast, as observed on healthy scans):
        @test check_scan_timestamp(mkgrh(pkt(ts + 0.8)), msg) === nothing
        # Stale header 4.9 hours behind (the actual failure mode):
        err = try
            check_scan_timestamp(mkgrh(pkt(ts - 17640)), msg)
            nothing
        catch e
            e
        end
        @test err isa RecipeConsistencyError
        @test occursin("20261124T022624Z", err.msg)
        @test occursin("-17640", err.msg)
        # Dual-domain rendering, exact for the round numbers chosen here:
        @test occursin("pktstart=$(pkt(ts - 17640))", err.msg)
        @test occursin("pktstart≈$(pkt(ts))", err.msg)
        @test occursin("≈ -17640000000 pktidx", err.msg)
        # PKTSTART=0 with hours-stale SYNCTIME (the disarm signature):
        err0 = try
            check_scan_timestamp(mkgrh(0), msg)
            nothing
        catch e
            e
        end
        @test err0 isa RecipeConsistencyError
        @test occursin("pktstart=0", err0.msg)
        # Generous tolerance honoured:
        @test check_scan_timestamp(mkgrh(pkt(ts - 100)), msg; tol=120) === nothing
        @test_throws RecipeConsistencyError check_scan_timestamp(mkgrh(pkt(ts - 100)), msg; tol=60)
        # Malformed/short messages are skipped (grh never touched):
        g = mkgrh(0)
        @test check_scan_timestamp(g, "targets:MeerKAT:array_1:") === nothing
        @test check_scan_timestamp(g, "not-a-targets-message") === nothing
    end

    @testset "slack_alert format" begin
        fr = FakeRedis()
        slack_alert(fr, ":warning: test alert")
        @test length(fr.published) == 1
        channel, text = fr.published[1]
        @test channel == SLACK_PROXY_CHANNEL == "slack-messages"
        @test occursin("$(SLACK_CHANNEL):[", text)
        # "<channel>:[<timestring> - <name>] <message>" (coordinator format):
        m = match(r"^meerkat-obs-log:\[(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2} \S+) - (\S+)\] (.*)$", text)
        @test m !== nothing
        @test m[2] == "bfr5_generator"
        @test m[3] == ":warning: test alert"
    end

    @testset "cal_solution_key" begin
        fr = FakeRedis()
        key = "array_1:cal_solutions:index"
        fr.zsets[key] = [1795455312.0 => "array_1:cal_solutions:20261123T172200Z",
                         1795487241.0 => "array_1:cal_solutions:20261124T015853Z"]
        # Newest solution at or before the given time:
        @test cal_solution_key(fr, "array_1", 1795487241.0) ==
              "array_1:cal_solutions:20261124T015853Z"
        @test cal_solution_key(fr, "array_1", 1795455312.0) ==
              "array_1:cal_solutions:20261123T172200Z"
        # No solution available: hard error, NOT the old hardcoded
        # 20220117T035342Z fallback:
        err = try
            cal_solution_key(fr, "array_1", 1795000000.0)
            nothing
        catch e
            e
        end
        @test err isa RecipeConsistencyError
        @test occursin("no cal solutions found", err.msg)
    end

    @testset "cal_solution parsing" begin
        function make_cal_hash(nants_str, ants)
            nants = parse(Int, nants_str)
            nchan = 2
            zeros_bytes(n) = String(fill(0x00, n))
            Dict{String,String}(
                "nants" => nants_str, "nchan" => string(nchan),
                "antenna_list" => "[" * join(ants, ", ") * "]",
                "refant" => first(ants),
                "cal_K" => zeros_bytes(nants * 2 * 16),
                "cal_B" => zeros_bytes(nants * 2 * nchan * 16),
                "cal_G" => zeros_bytes(nants * 2 * 16),
                "cal_all" => zeros_bytes(nants * 2 * nchan * 16))
        end
        fr = FakeRedis()
        calkey = "array_1:cal_solutions:20261124T015853Z"
        fr.hashes[calkey] = make_cal_hash("3", ["m000", "m001", "m002"])
        nants, nchan, ants, cals = cal_solution(fr, calkey)
        @test nants == 3 && nchan == 2
        @test ants == ["m000", "m001", "m002"]
        @test size(cals[:cal_K]) == (3, 2)
        @test size(cals[:cal_B]) == (3, 2, 2)
        # Internally inconsistent cal (nants vs antenna_list):
        fr.hashes["array_1:cal_solutions:BAD"] = make_cal_hash("4", ["m000", "m001", "m002"])
        err = try
            cal_solution(fr, "array_1:cal_solutions:BAD")
            nothing
        catch e
            e
        end
        @test err isa RecipeConsistencyError
        @test occursin("internally inconsistent", err.msg)
    end

    @testset "subarray2grh (Layer C)" begin
        fr = FakeRedis()
        fr.lists["coordinator:allocated_hosts:array_1"] =
            ["blpn64/0", "blpn66/0", "blpn68/0"]

        # All hostinsts agree: first non-empty status hash wins, as before.
        set_status!(fr, "blpn64/0", Dict("NANTS" => "62"))
        set_status!(fr, "blpn66/0", Dict("NANTS" => "62"))
        set_status!(fr, "blpn68/0", Dict("NANTS" => "62"))
        grh = subarray2grh(fr, "array_1")
        @test grh[:nants] == 62

        # Disagreement (the 2026-11-24 failure mode: 34 stale, 30 fresh)
        # throws with the terse summary:
        set_status!(fr, "blpn68/0", Dict("NANTS" => "55"))
        err = try
            subarray2grh(fr, "array_1")
            nothing
        catch e
            e
        end
        @test err isa RecipeConsistencyError
        @test occursin("NANTS disagreement across 3 hostinsts", err.msg)
        @test occursin("55 (n=1), 62 (n=2)", err.msg)

        # No allocated hostinsts at all: empty header (unchanged behaviour).
        fr2 = FakeRedis()
        grh2 = subarray2grh(fr2, "array_1")
        @test isempty(grh2)

        # Status hashes present but without NANTS: warns and falls back to
        # first non-empty hash.
        fr3 = FakeRedis()
        fr3.lists["coordinator:allocated_hosts:array_1"] = ["blpn64/0"]
        fr3.hashes["bluse://blpn64/0/status"] = Dict{String,String}("OBSID" => "x")
        grh3 = subarray2grh(fr3, "array_1")
        @test grh3[:obsid] == "x"
    end

    @testset "targets2bfr refuses + slacks on inconsistency" begin
        fr = FakeRedis()
        fr.lists["coordinator:allocated_hosts:array_1"] =
            ["blpn64/0", "blpn66/0"]
        set_status!(fr, "blpn64/0", Dict("NANTS" => "62"))
        set_status!(fr, "blpn66/0", Dict("NANTS" => "55"))
        msg = "targets:MeerKAT:array_1:20261124T022624Z"
        # The RecipeConsistencyError propagates (listener logs it) ...
        err = try
            targets2bfr(fr, msg, mktempdir())
            nothing
        catch e
            e
        end
        @test err isa RecipeConsistencyError
        # ... and a Slack alert was published for it:
        @test length(fr.published) == 1
        channel, text = fr.published[1]
        @test channel == "slack-messages"
        @test occursin("refused to emit recipe for `$msg`", text)
        @test occursin("NANTS disagreement across 2 hostinsts", text)
    end

    @testset "notify_bfr5!" begin
        fr = FakeRedis()
        path = "/home/obs/bfr5/MeerKAT-array_1-20220720T183706Z.bfr5"
        notify_bfr5!(fr, path)
        @test length(fr.published) == 1
        channel, message = fr.published[1]
        @test channel == BFR5_CHANNEL == "bfr5_generated"
        @test message == path
        # Failures are logged and swallowed, never thrown (notification is
        # best effort; stagers fall back to reading the file over NFS):
        notify_bfr5!(BrokenRedis(), path)
        @test length(fr.published) == 1
    end

    @testset "bfr5_message" begin
        fr = FakeRedis()
        path = "/home/obs/bfr5/MeerKAT-array_1-20220720T183706Z.bfr5"
        # No allocation list -> plain path, meaning "stage everywhere":
        @test bfr5_message(fr, path, "array_1") == path
        # Allocated hostinsts -> deduplicated, sorted host list appended:
        fr.lists["coordinator:allocated_hosts:array_1"] =
            ["blpn66/0", "blpn64/1", "blpn64/0"]
        @test bfr5_message(fr, path, "array_1") == path * " blpn64,blpn66"
    end

    @testset "parse_alert" begin
        @test parse_alert("conf_complete:array_1") == ("array_1", :configure)
        @test parse_alert("conf_complete:array_1\n") == ("array_1", :configure)
        @test parse_alert("other alert") === nothing
        @test parse_alert("") === nothing
    end

    @testset "cal_ts" begin
        @test cal_ts("array_1:cal_solutions:20261124T015853Z") ==
              datetime2unix(DateTime(2026, 11, 24, 1, 58, 53))
        @test cal_ts("array_1:cal_solutions:BAD") === nothing
    end

    @testset "check_cal_session" begin
        start = 1795480000.0  # 2026-11-23T21:46:40Z
        @test check_cal_session(
            "array_1:cal_solutions:20261124T015853Z", start) === nothing
        err = try
            check_cal_session("array_1:cal_solutions:20261123T172200Z", start)
            nothing
        catch e
            e
        end
        @test err isa RecipeConsistencyError
        @test occursin("does not belong to the current session", err.msg)
        # Unparseable key names are refused conservatively:
        @test_throws RecipeConsistencyError check_cal_session("bogus", start)
    end

    @testset "configure_handler" begin
        clear_session_state!()
        fr = FakeRedis()
        fr.lists["array_1:antennas"] = ["m000", "m001"]
        configure_handler(fr, "conf_complete:array_1")
        state = SESSION_STATES["array_1"]
        @test !state.no_cal && state.antennas == ["m000", "m001"]
        # The anchor is persisted with a TTL:
        @test fr.hashes[SESSION_KEY_PREFIX * "array_1"]["antennas"] == "m000,m001"
        @test (SESSION_KEY_PREFIX * "array_1", 24 * 3600) in fr.expirations
        # Unrelated alerts are ignored:
        configure_handler(fr, "unrelated alert")
        @test length(SESSION_STATES) == 1
        clear_session_state!()
    end

    @testset "session_cal_solution_key" begin
        key = "array_1:cal_solutions:index"
        session_start = 1795480000.0  # 2026-11-23T21:46:40Z
        tstart = 1795487200.0         # tstart+65 selects the freshest solution
        fresh = 1795487241.0 => "array_1:cal_solutions:20261124T015853Z"
        stale = 1795455312.0 => "array_1:cal_solutions:20261123T172200Z"

        # Session solution selectable: returned immediately, no alerts.
        clear_session_state!()
        fr = FakeRedis()
        fr.zsets[key] = [stale, fresh]
        SESSION_STATES["array_1"] =
            SessionState(session_start, String[], false, false, 0)
        @test session_cal_solution_key(fr, "array_1", session_start,
                                       tstart) == fresh.second
        @test isempty(fr.published)

        # Only a previous-session solution: bounded wait, then a latched
        # refusal with exactly one alert:
        clear_session_state!()
        fr = FakeRedis()
        fr.zsets[key] = [stale]
        err = try
            session_cal_solution_key(fr, "array_1", session_start, tstart;
                                     wait_s=0.2, poll_s=0.05)
            nothing
        catch e
            e
        end
        @test err isa RecipeUnavailableError
        @test SESSION_STATES["array_1"].no_cal
        @test SESSION_STATES["array_1"].no_cal_scans == 1
        @test length(fr.published) == 1
        @test occursin("no telstate cal solution", fr.published[1][2])

        # Latched: immediate refusal, counter increments, no new alert:
        err = try
            session_cal_solution_key(fr, "array_1", session_start, tstart)
            nothing
        catch e
            e
        end
        @test err isa RecipeUnavailableError
        @test occursin("latched cal-less", err.msg)
        @test length(fr.published) == 1
        @test SESSION_STATES["array_1"].no_cal_scans == 2

        # Recovery: once the session solution appears, the latch clears and
        # a single recovery alert is published:
        push!(fr.zsets[key], fresh)
        @test session_cal_solution_key(fr, "array_1", session_start,
                                       tstart) == fresh.second
        @test !SESSION_STATES["array_1"].no_cal
        @test length(fr.published) == 2
        @test occursin("arrived after 2 scans withheld", fr.published[2][2])

        # An empty index behaves like a stale-only index:
        clear_session_state!()
        fr = FakeRedis()
        err = try
            session_cal_solution_key(fr, "array_1", session_start, tstart;
                                     wait_s=0.1, poll_s=0.05)
            nothing
        catch e
            e
        end
        @test err isa RecipeUnavailableError
        @test length(fr.published) == 1
        clear_session_state!()
    end

    @testset "session_start_for and restore_session_state" begin
        clear_session_state!()
        fr = FakeRedis()
        # No live state and no persisted anchor:
        @test session_start_for(fr, "array_1") === nothing
        # Persisted anchor with a matching current antenna list is adopted:
        fr.lists["array_1:antennas"] = ["m000", "m001"]
        hmset(fr, SESSION_KEY_PREFIX * "array_1",
              Dict("start" => "1795480000.0", "antennas" => "m000,m001",
                   "recorded" => "x"))
        @test restore_session_state(fr, "array_1") == 1795480000.0
        @test session_start_for(fr, "array_1") == 1795480000.0
        @test SESSION_STATES["array_1"].start == 1795480000.0
        # Live state wins over the persisted anchor:
        SESSION_STATES["array_1"].start = 1795999999.0
        @test session_start_for(fr, "array_1") == 1795999999.0
        # A configuration change since the anchor invalidates it:
        clear_session_state!()
        fr.lists["array_1:antennas"] = ["m000", "m002"]
        @test restore_session_state(fr, "array_1") === nothing
        # An empty current antenna list cannot falsify the anchor -> adopted:
        delete!(fr.lists, "array_1:antennas")
        @test restore_session_state(fr, "array_1") == 1795480000.0
        clear_session_state!()
    end

    @testset "refuse_unverified_session!" begin
        clear_session_state!()
        fr = FakeRedis()
        err = try
            refuse_unverified_session!(fr, "array_9")
            nothing
        catch e
            e
        end
        @test err isa RecipeUnavailableError
        @test length(fr.published) == 1
        # Alerted once per subarray until the next configure:
        err = try
            refuse_unverified_session!(fr, "array_9")
            nothing
        catch e
            e
        end
        @test err isa RecipeUnavailableError
        @test length(fr.published) == 1
        # A configure alert re-arms the alert for that subarray:
        configure_handler(fr, "conf_complete:array_9")
        err = try
            refuse_unverified_session!(fr, "array_9")
            nothing
        catch e
            e
        end
        @test err isa RecipeUnavailableError
        @test length(fr.published) == 2
        clear_session_state!()
    end

end
