@testset "translate dispatch" begin
    using PowerCoreOpenAPIModels: ACBus
    using PowerOperationsOpenAPIModels: ThermalStandard

    led = PSU.Ledger()
    rep = PSU.ConversionReport()
    ctx = PSU.TranslationContext(led, rep, 100.0)

    PSU.assign_id!(led, "uuid-bus")
    raw_bus = Dict{String, Any}(
        "__metadata__" => Dict("type" => "ACBus"),
        "internal" => Dict("uuid" => Dict("value" => "uuid-bus")),
        "name" => "nodeA", "number" => 1, "available" => true,
        "bustype" => "REF", "base_voltage" => 230.0,
    )
    out = PSU.translate_component(raw_bus, ctx)
    @test length(out) == 1
    @test typeof(out[1]) === ACBus
    @test out[1].id == 1
    @test out[1].name == "nodeA"

    PSU.assign_id!(led, "uuid-widget")
    raw_widget = Dict{String, Any}(
        "__metadata__" => Dict("type" => "Widget"),
        "internal" => Dict("uuid" => Dict("value" => "uuid-widget")),
    )
    @test isempty(PSU.translate_component(raw_widget, ctx))
    @test rep.unmapped_types["Widget"] == 1
    @test PSU.is_skipped(led, "uuid-widget")

    @testset "cascaded skip" begin
        led2 = PSU.Ledger()
        rep2 = PSU.ConversionReport()
        ctx2 = PSU.TranslationContext(led2, rep2, 100.0)

        PSU.assign_id!(led2, "uuid-gadget")
        raw_gadget = Dict{String, Any}(
            "__metadata__" => Dict("type" => "Gadget"),
            "internal" => Dict("uuid" => Dict("value" => "uuid-gadget")),
        )
        PSU.translate_component(raw_gadget, ctx2)

        PSU.assign_id!(led2, "uuid-dependent")
        raw_dependent = Dict{String, Any}(
            "__metadata__" => Dict("type" => "ACBus"),
            "internal" => Dict("uuid" => Dict("value" => "uuid-dependent")),
            "name" => "nodeB",
            "area" => Dict("value" => "uuid-gadget"),
        )
        out_dependent = PSU.translate_component(raw_dependent, ctx2)
        @test isempty(out_dependent)
        @test rep2.cascaded_skips["ACBus"] == 1
        @test PSU.is_skipped(led2, "uuid-dependent")
    end

    @testset "root skip wins over cascade" begin
        led4 = PSU.Ledger()
        rep4 = PSU.ConversionReport()
        ctx4 = PSU.TranslationContext(led4, rep4, 100.0)

        PSU.assign_id!(led4, "uuid-gadget2")
        raw_gadget2 = Dict{String, Any}(
            "__metadata__" => Dict("type" => "Gadget"),
            "internal" => Dict("uuid" => Dict("value" => "uuid-gadget2")),
        )
        PSU.translate_component(raw_gadget2, ctx4)

        PSU.assign_id!(led4, "uuid-widget2")
        raw_widget2 = Dict{String, Any}(
            "__metadata__" => Dict("type" => "Widget"),
            "internal" => Dict("uuid" => Dict("value" => "uuid-widget2")),
            "area" => Dict("value" => "uuid-gadget2"),
        )
        out_widget2 = PSU.translate_component(raw_widget2, ctx4)
        @test isempty(out_widget2)
        @test rep4.unmapped_types["Widget"] == 1
        @test !haskey(rep4.cascaded_skips, "Widget")
        @test PSU.is_skipped(led4, "uuid-widget2")
    end

    @testset "base_power synthesized only where the model declares it" begin
        led3 = PSU.Ledger()
        rep3 = PSU.ConversionReport()
        ctx3 = PSU.TranslationContext(led3, rep3, 100.0)

        PSU.assign_id!(led3, "uuid-bus3")
        raw_bus3 = Dict{String, Any}(
            "__metadata__" => Dict("type" => "ACBus"),
            "internal" => Dict("uuid" => Dict("value" => "uuid-bus3")),
            "name" => "nodeD", "number" => 3, "available" => true,
            "bustype" => "REF", "base_voltage" => 230.0,
        )
        PSU.translate_component(raw_bus3, ctx3)

        # A minimal but schema-valid ThermalStandard: every PSY6-required field
        # (active_power, active_power_limits, operation_cost, rating, reactive_power,
        # status) needs a value, since OpenAPI.jl 1.x's immutable structs reject missing
        # required keywords instead of defaulting them like the pre-migration model
        # runtime did. `base_power` is deliberately absent — that is what this test checks.
        PSU.assign_id!(led3, "uuid-gen")
        raw_gen = Dict{String, Any}(
            "__metadata__" => Dict("type" => "ThermalStandard"),
            "internal" => Dict("uuid" => Dict("value" => "uuid-gen")),
            "name" => "gen1",
            "available" => true,
            "status" => true,
            "bus" => Dict("value" => "uuid-bus3"),
            "active_power" => 0.0,
            "reactive_power" => 0.0,
            "rating" => 0.0,
            "active_power_limits" => Dict{String, Any}("min" => 0.0, "max" => 0.0),
            "operation_cost" => Dict{String, Any}(
                "__metadata__" => Dict("type" => "ThermalGenerationCost"),
                "fixed" => 0.0,
                "shut_down" => 0.0,
                "start_up" => 0.0,
                "variable" => Dict{String, Any}(
                    "__metadata__" => Dict("type" => "CostCurve"),
                    "power_units" => "NATURAL_UNITS",
                    "value_curve" => Dict{String, Any}(
                        "__metadata__" => Dict("type" => "InputOutputCurve"),
                        "function_data" => Dict{String, Any}(
                            "__metadata__" => Dict("type" => "LinearFunctionData"),
                            "constant_term" => 0.0,
                            "proportional_term" => 0.0,
                        ),
                    ),
                    "vom_cost" => Dict{String, Any}(
                        "__metadata__" => Dict("type" => "InputOutputCurve"),
                        "function_data" => Dict{String, Any}(
                            "__metadata__" => Dict("type" => "LinearFunctionData"),
                            "constant_term" => 0.0,
                            "proportional_term" => 0.0,
                        ),
                    ),
                ),
            ),
        )
        out_gen = PSU.translate_component(raw_gen, ctx3)
        @test length(out_gen) == 1
        @test typeof(out_gen[1]) === ThermalStandard
        @test out_gen[1].base_power == 100.0

        # PowerSystems 5.12's misspelled fuel names take the PSY6 spelling.
        raw_gen["fuel"] = "TIREDERIVED_FUEL"
        @test only(PSU.translate_component(raw_gen, ctx3)).fuel.value == "TIRE_DERIVED_FUEL"
        # A value the schema rejects names the component, field and value.
        raw_gen["fuel"] = "NOT_A_FUEL"
        err = try
            PSU.translate_component(raw_gen, ctx3)
        catch e
            e
        end
        @test err isa PSU.Psy5FormatError
        @test occursin("ThermalStandard \"gen1\": field fuel value \"NOT_A_FUEL\"", err.msg)
        delete!(raw_gen, "fuel")

        PSU.assign_id!(led3, "uuid-bus2")
        raw_bus2 = Dict{String, Any}(
            "__metadata__" => Dict("type" => "ACBus"),
            "internal" => Dict("uuid" => Dict("value" => "uuid-bus2")),
            "name" => "nodeC", "number" => 2, "available" => true,
            "bustype" => "REF", "base_voltage" => 230.0,
        )
        out_bus2 = PSU.translate_component(raw_bus2, ctx3)
        @test length(out_bus2) == 1
        @test typeof(out_bus2[1]) === ACBus
        @test !(:base_power in fieldnames(ACBus))
    end

    @testset "has_translator" begin
        @test PSU.has_translator("Line")
        @test PSU.has_translator("ThermalStandard")
        for name in
            ("Arc", "MonitoredLine", "ConstantReserve", "VariableReserve", "Transformer2W",
            "TapTransformer",
            "PhaseShiftingTransformer", "Transformer3W", "TModelHVDCLine")
            @test PSU.has_translator(name)
        end
        @test !PSU.has_translator("NotARealType")
    end

    @testset "DIRECT_TYPES" begin
        @test length(PSU.DIRECT_TYPES) == 23
        @test !(:Arc in PSU.DIRECT_TYPES)
        # PSY6 folded MonitoredLine into Line; it has its own translator.
        @test !(:MonitoredLine in PSU.DIRECT_TYPES)
        @test !(:ExponentialLoad in PSU.DIRECT_TYPES)
        @test !(:MonitoredLine in PSU.DIRECT_TYPES)
        @test !(:FixedAdmittance in PSU.DIRECT_TYPES)
        @test !(:TwoTerminalGenericHVDCLine in PSU.DIRECT_TYPES)
        @test !(:TwoTerminalLCCLine in PSU.DIRECT_TYPES)
        @test !(:TwoTerminalVSCLine in PSU.DIRECT_TYPES)
        @test !(:InterconnectingConverter in PSU.DIRECT_TYPES)
        @test !(:HydroPumpTurbine in PSU.DIRECT_TYPES)
        # Has a translator, but one that only throws: PSY5 records no base_current.
        @test !(:TModelHVDCLine in PSU.DIRECT_TYPES)
        for name in PSU.DIRECT_TYPES
            @test nameof(PSU.openapi_type(name)) == name
        end
    end

    @testset "Arc: from/to renamed to from_id/to_id" begin
        led5 = PSU.Ledger()
        rep5 = PSU.ConversionReport()
        ctx5 = PSU.TranslationContext(led5, rep5, 100.0)

        PSU.assign_id!(led5, "uuid-arc-from")
        PSU.assign_id!(led5, "uuid-arc-to")
        PSU.assign_id!(led5, "uuid-arc")
        raw_arc = Dict{String, Any}(
            "__metadata__" => Dict("type" => "Arc"),
            "internal" => Dict("uuid" => Dict("value" => "uuid-arc")),
            "from" => Dict("value" => "uuid-arc-from"),
            "to" => Dict("value" => "uuid-arc-to"),
        )
        out_arc = PSU.translate_component(raw_arc, ctx5)
        @test length(out_arc) == 1
        arc = out_arc[1]
        @test typeof(arc) === PSU.PCOM.Arc
        @test arc.from_id == PSU.lookup_id(led5, "uuid-arc-from")
        @test arc.to_id == PSU.lookup_id(led5, "uuid-arc-to")
        @test isempty(rep5.unmapped_fields)
    end

    @testset "MonitoredLine: becomes a Line with operational_flow_limit" begin
        led = PSU.Ledger()
        rep = PSU.ConversionReport()
        ctx = PSU.TranslationContext(led, rep, 100.0)

        PSU.assign_id!(led, "uuid-ml-arc")
        PSU.assign_id!(led, "uuid-ml")
        raw_ml = Dict{String, Any}(
            "__metadata__" => Dict("type" => "MonitoredLine"),
            "internal" => Dict("uuid" => Dict("value" => "uuid-ml")),
            "name" => "inter_area_line",
            "available" => true,
            "active_power_flow" => 0.0,
            "reactive_power_flow" => 0.0,
            "arc" => Dict("value" => "uuid-ml-arc"),
            "r" => 0.01,
            "x" => 0.1,
            "b" => Dict("from" => 0.0, "to" => 0.0),
            "g" => Dict("from" => 0.0, "to" => 0.0),
            "flow_limits" => Dict("from_to" => 7.0, "to_from" => 6.0),
            "rating" => 10.0,
            "angle_limits" => Dict("min" => -1.57, "max" => 1.57),
            "rating_b" => nothing,
            "rating_c" => nothing,
        )
        out = PSU.translate_component(raw_ml, ctx)
        @test length(out) == 1
        line = only(out)
        @test nameof(typeof(line)) === :Line
        @test line.id == PSU.lookup_id(led, "uuid-ml")
        @test line.rating == 10.0
        limit = line.operational_flow_limit
        @test (limit.from_to_min, limit.from_to_max) == (0.0, 7.0)
        @test (limit.to_from_min, limit.to_from_max) == (0.0, 6.0)
        # flow_limits is carried, not reported dropped.
        @test isempty(rep.unmapped_fields)
        @test isempty(rep.unmapped_types)
    end

    @testset "TwoTerminalGenericHVDCLine: rating from active_power_limits_from" begin
        led = PSU.Ledger()
        rep = PSU.ConversionReport()
        ctx = PSU.TranslationContext(led, rep, 100.0)

        PSU.assign_id!(led, "uuid-dc-arc")
        PSU.assign_id!(led, "uuid-dc")
        raw_dc = Dict{String, Any}(
            "__metadata__" =>
                Dict("module" => "PowerSystems", "type" => "TwoTerminalGenericHVDCLine"),
            "internal" => Dict("uuid" => Dict("value" => "uuid-dc")),
            "name" => "DCL2",
            "available" => true,
            "active_power_flow" => 0.0,
            "arc" => Dict("value" => "uuid-dc-arc"),
            "active_power_limits_from" => Dict("min" => -30.0, "max" => 25.0),
            "active_power_limits_to" => Dict("min" => -30.0, "max" => 30.0),
            "reactive_power_limits_from" => Dict("min" => -30.0, "max" => 30.0),
            "reactive_power_limits_to" => Dict("min" => -30.0, "max" => 30.0),
            "loss" => Dict{String, Any}(
                "__metadata__" => Dict(
                    "module" => "InfrastructureSystems",
                    "type" => "InputOutputCurve",
                    "parameters" => ["LinearFunctionData"],
                ),
                "input_at_zero" => nothing,
                "function_data" => Dict{String, Any}(
                    "__metadata__" => Dict(
                        "module" => "InfrastructureSystems",
                        "type" => "LinearFunctionData",
                    ),
                    "constant_term" => 0.0,
                    "proportional_term" => 0.01,
                ),
            ),
        )
        line = only(PSU.translate_component(raw_dc, ctx))
        @test nameof(typeof(line)) === :TwoTerminalGenericHVDCLine
        @test line.rating == 25.0
        # The limits' min and the `_to` side have no PSY6 home, so they stay reported.
        @test haskey(
            rep.unmapped_fields,
            ("TwoTerminalGenericHVDCLine", "active_power_limits_from"),
        )

        delete!(raw_dc, "active_power_limits_from")
        @test_throws PSU.Psy5FormatError PSU.translate_component(
            raw_dc,
            PSU.TranslationContext(led, PSU.ConversionReport(), 100.0),
        )
    end

    @testset "ExponentialLoad: α/β renamed to alpha/beta" begin
        led6 = PSU.Ledger()
        rep6 = PSU.ConversionReport()
        ctx6 = PSU.TranslationContext(led6, rep6, 100.0)

        PSU.assign_id!(led6, "uuid-bus6")
        raw_bus6 = Dict{String, Any}(
            "__metadata__" => Dict("type" => "ACBus"),
            "internal" => Dict("uuid" => Dict("value" => "uuid-bus6")),
            "name" => "nodeE", "number" => 6, "available" => true,
            "bustype" => "REF", "base_voltage" => 230.0,
        )
        PSU.translate_component(raw_bus6, ctx6)

        PSU.assign_id!(led6, "uuid-expload")
        raw_expload = Dict{String, Any}(
            "__metadata__" => Dict("type" => "ExponentialLoad"),
            "internal" => Dict("uuid" => Dict("value" => "uuid-expload")),
            "name" => "load1", "available" => true,
            "bus" => Dict("value" => "uuid-bus6"),
            "active_power" => 1.0, "reactive_power" => 0.5,
            "α" => 1.5, "β" => 2.0,
            "max_active_power" => 2.0, "max_reactive_power" => 1.0,
            "conformity" => "CONFORMING",
        )
        out_expload = PSU.translate_component(raw_expload, ctx6)
        @test length(out_expload) == 1
        load = out_expload[1]
        @test typeof(load) === PSU.POOM.ExponentialLoad
        @test load.alpha == 1.5
        @test load.beta == 2.0
        @test isempty(rep6.unmapped_fields)
    end
end

@testset "translate HVDC setpoints and rating" begin
    limits = Dict("min" => -3.0, "max" => 2.0)
    line = Dict{String, Any}(
        "active_power_limits_from" => limits, "active_power_limits_to" => limits,
    )
    @test PSU._with_rating_from_limits(line)["rating"] == 2.0

    vsc = Dict{String, Any}(
        "name" => "vsc", "rated_dc_voltage" => 400.0,
        "dc_control_from" => "DC_VOLTAGE", "dc_setpoint_from" => 1.05,
        "ac_control_from" => "AC_REACTIVE_POWER", "ac_setpoint_from" => 0.9,
        "remote_bus_control_from" => 0,
        "dc_control_to" => "DC_POWER", "dc_setpoint_to" => 0.4,
        "ac_control_to" => "AC_REACTIVE_POWER", "ac_setpoint_to" => 1.0,
        "remote_bus_control_to" => 0,
    )
    split = PSU._vsc_setpoints(
        vsc,
        PSU.TranslationContext(PSU.Ledger(), PSU.ConversionReport(), 100.0),
    )
    @test split["dc_voltage_setpoint_from"] == 1.05
    @test split["power_factor_setpoint_from"] == 0.9
    @test split["dc_power_setpoint_to"] == 0.4
    @test !haskey(split, "dc_setpoint_from")
end
