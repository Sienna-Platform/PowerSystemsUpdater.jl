# Every PSY5 type in the corpus that has no PSY6 counterpart. Empty: all 35 measured types
# either match by name or have an explicit translator. A new entry here is a finding about
# SiennaSchemas, not a licence to ignore it.
const KNOWN_GAPS = String[]

# Systems whose output cannot be read back by PSY6's own reader because of a defect in
# SiennaSchemas, not in this translator. Each entry must name the schema defect.
#
# Empty: the two former entries were both fixed upstream. AverageRateCurve.function_data is
# now typed IncrementalCurveFunctionData, so AverageRateCurve{PiecewiseStepData} round-trips;
# and MarketBidCost's bare-scalar shut_down/no_load_cost is promoted to a constant
# InputOutputCurve by src/translate/fields.jl, which the schema sanctions.
const KNOWN_ROUNDTRIP_GAPS = Dict{String, String}()

# Systems that fail conversion outright, in both cases because PSY5 holds something PSY6 has
# no way to represent, and the translator throws `Psy5FormatError` rather than converting or
# dropping it — intentional, not a bug in the translator.
#
# Most entries: a PSY5 value field holds an embedded time-series pointer
# (`__metadata__.type` of `ForecastKey` or `StaticTimeSeriesKey`) instead of a literal value,
# and PSY6 has no field type for an embedded time-series reference.
#
# The two `TModelHVDCLine` entries: PSY6 per-unitizes that type against a required
# `base_current` (A) which PSY5 does not record and the schema gives no default for. See the
# `translate(::Val{:TModelHVDCLine}, ...)` header in src/translate/dispatch.jl.
#
# `c_sys14_hvdc_vsc`: a `TwoTerminalVSCLine` controls DC voltage with `rated_dc_voltage` of
# 0.0. PSY5 stores the setpoint per unit of that voltage and PSY6 stores it in kV, so there is
# no base to convert against.
const KNOWN_CONVERSION_GAPS = Dict(
    "c_linear_fuel_test_ts" => "FuelCurve.fuel_cost is a time-series pointer",
    "c_market_bid_cost" => "MarketBidCost.incremental_offer_curves is a time-series pointer",
    "c_pwl_incremental_fuel_test_ts" => "FuelCurve.fuel_cost is a time-series pointer",
    "c_pwl_io_fuel_test_ts" => "FuelCurve.fuel_cost is a time-series pointer",
    "c_quadratic_fuel_test_ts" => "FuelCurve.fuel_cost is a time-series pointer",
    "c_sys5_hybrid" => "MarketBidCost.incremental_offer_curves is a time-series pointer",
    "c_sys5_hybrid_ed" => "MarketBidCost.incremental_offer_curves is a time-series pointer",
    "c_sys5_hybrid_uc" => "MarketBidCost.incremental_offer_curves is a time-series pointer",
    "c_sys5_re_fuel_cost" => "FuelCurve.fuel_cost is a time-series pointer",
    "c_sys14_hvdc_vsc" => "TwoTerminalVSCLine dc_setpoint has no rated_dc_voltage base",
    "MTHVDC_two_RTS_DA_sys_noForecast" => "TModelHVDCLine has no base_current",
    "sys10_pjm_ac_dc" => "TModelHVDCLine has no base_current",
)

"""
System names this test suite hardcodes elsewhere (`test_convert.jl`,
`test_python_load.jl`, `test_time_series.jl`, `test_translate_transformers.jl`).
`test/fixtures/generate_fixtures.jl` must produce every one of them.

A total-count assertion cannot tell the 103-system real corpus apart from the smaller
fixture set the generator produces, and asserting the wrong count against whichever one is
actually present is worse than asserting nothing — so membership is checked by name instead,
which holds for either corpus.
"""
const REQUIRED_SYSTEMS = Set([
    "c_sys5", "c_linear_fuel_test", "c_sys5_hy_uc", "c_sys5_hybrid", "c_sys5_hybrid_uc",
    "c_sys5_hybrid_ed", "test_RTS_GMLC_sys_with_hybrid",
    "case10_radial_series_reductions",
    "c_duration_test", "c_sys5_uc", "c_sys5_hy_ed", "c_sys5_all_components", "c_sys14",
])

function _corpus_systems()
    root = joinpath(@__DIR__, "..", "data")
    paths = String[]
    for category in ("PSISystems", "PSITestSystems")
        dir = joinpath(root, category)
        if !isdir(dir)
            continue
        end
        for f in readdir(dir)
            if endswith(f, "_metadata.json") || endswith(f, ".h5")
                continue
            end
            push!(paths, joinpath(dir, f))
        end
    end
    return paths
end

@testset "corpus conversion" begin
    systems = _corpus_systems()
    if !require_corpus_systems(
        systems,
        "data/ contains no systems. Generate them with " *
        "scripts/psy5_case_generator/psb_case_generator.jl or " *
        "test/fixtures/generate_fixtures.jl",
    )
        # already reported by require_corpus_systems above
    else
        @info "converting corpus" count = length(systems)
        report = PSU.ConversionReport()
        failures = Tuple{String, String}[]

        mktempdir() do tmp
            for path in systems
                out = joinpath(tmp, basename(path))
                try
                    PSU.convert_system(path, out; report = report, force = true)
                catch e
                    push!(failures, (basename(path), sprint(showerror, e)))
                end
            end
        end

        present = Set(basename.(systems))
        missing_required = setdiff(REQUIRED_SYSTEMS, present)
        if !isempty(missing_required)
            @error "required system(s) missing from the corpus" missing =
                collect(missing_required)
        end
        @test isempty(missing_required)

        unexpected_failures = [p for p in failures if !haskey(KNOWN_CONVERSION_GAPS, p[1])]
        for (name, message) in unexpected_failures
            @error "conversion failed and is not a known conversion gap" system = name message
        end
        @test isempty(unexpected_failures)

        # A known gap that starts passing means the translator was fixed — remove the
        # entry rather than leaving a stale exemption that hides a future regression.
        # Restricted to gaps this run actually swept, same reasoning as the round-trip tier.
        present_conversion_gaps =
            filter(k -> k in present, collect(keys(KNOWN_CONVERSION_GAPS)))
        stale_conversion_gaps =
            [k for k in present_conversion_gaps if !any(p -> p[1] == k, failures)]
        for name in stale_conversion_gaps
            @warn "KNOWN_CONVERSION_GAPS entry now passes; remove it" system = name
        end
        @test isempty(stale_conversion_gaps)

        @test length(report.systems) == length(systems)

        unexpected = setdiff(keys(report.unmapped_types), KNOWN_GAPS)
        if !isempty(unexpected)
            @error "unmapped types not in KNOWN_GAPS" types = collect(unexpected)
            println(sprint(show, MIME("text/plain"), report))
        end
        @test isempty(unexpected)
        # A HybridSystem is a plant attribute in PSY6, so its own time series cascade.
        @test issubset(keys(report.cascaded_skips), ["HybridSystem"])

        @test !isempty(report.unmapped_fields)
        @test haskey(report.unmapped_fields, ("TapTransformer", "tap_limits"))

        # Every recorded dropped field is a finding about the PSY5 -> PSY6 mapping and is
        # the point of this package. Print, never assert empty.
        println(sprint(show, MIME("text/plain"), report))
    end
end

# The document *and* its sidecar must both come back. The sidecar half is what makes this a
# real round trip now that it is rewritten rather than copied: PSY6 addresses arrays by
# content hash through a catalog PSU writes, so a mistake there produces a bundle that reads
# as a System with no time series rather than an error.
@testset "corpus round trip" begin
    systems = _corpus_systems()
    if !require_corpus_systems(systems, "data/ contains no systems for round-trip testing")
        # already reported by require_corpus_systems above
    else
        broke = Tuple{String, String}[]
        mktempdir() do tmp
            for path in systems
                name = basename(path)
                out = joinpath(tmp, name)
                try
                    PSU.convert_system(path, out; force = true)
                    PSU.PCOM.read_document(joinpath(out, "system.json"))
                    # The document is only half the bundle. The sidecar is opened with the
                    # very call `from_openapi` makes to adopt it as the System's time series
                    # store, so a sidecar that opens here is one PSY6 can read. A
                    # byte-copied PSY5 sidecar fails this outright: it has no catalog.
                    sidecar = joinpath(out, PSU.TIME_SERIES_FILENAME)
                    if isfile(sidecar)
                        store =
                            IS.open_deserialized_infrastore_store(sidecar, nothing, true)
                        IS.close!(store)
                    end
                catch e
                    push!(broke, (name, first(split(sprint(showerror, e), "\n"))))
                end
            end
        end

        # A system in KNOWN_CONVERSION_GAPS never reaches read_document or the sidecar
        # open — convert_system itself throws — so it shows up here too and must be exempted
        # the same way, or every one of those systems would double as an "unexpected"
        # round-trip failure.
        unexpected = [
            p for p in broke if
            !haskey(KNOWN_ROUNDTRIP_GAPS, p[1]) && !haskey(KNOWN_CONVERSION_GAPS, p[1])
        ]
        for (name, message) in unexpected
            @error "round trip failed and is not a known schema gap" system = name message
        end
        @test isempty(unexpected)

        # A known gap that starts passing means the schema was fixed upstream — remove the
        # entry rather than leaving a stale exemption that hides a future regression.
        # Restricted to gaps this run actually swept: the smaller fixture corpus
        # legitimately omits some of them, and an omitted system is not a passing one.
        present = Set(basename.(systems))
        applicable_gaps = filter(k -> k in present, collect(keys(KNOWN_ROUNDTRIP_GAPS)))
        stale = [k for k in applicable_gaps if !any(p -> p[1] == k, broke)]
        for name in stale
            @warn "KNOWN_ROUNDTRIP_GAPS entry now passes; remove it" system = name
        end
        @test isempty(stale)
    end
end
