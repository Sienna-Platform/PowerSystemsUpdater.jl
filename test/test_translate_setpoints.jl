function _setpoint_raw(type_name, uuid; kwargs...)
    raw = Dict{String, Any}(
        "__metadata__" => Dict("type" => type_name),
        "internal" => Dict("uuid" => Dict("value" => uuid)),
    )
    for (key, value) in kwargs
        raw[String(key)] = value
    end
    return raw
end

function _setpoint_ctx(uuids...; regulated = Set{String}())
    led = PSU.Ledger()
    for uuid in uuids
        PSU.assign_id!(led, uuid)
    end
    rep = PSU.ConversionReport()
    return PSU.TranslationContext(led, rep, 100.0, regulated), rep
end

@testset "solved state and setpoints" begin
    @testset "SynchronousCondenser: reactive_power becomes reactive_power_setpoint" begin
        ctx, rep = _setpoint_ctx("c", "b")
        raw = _setpoint_raw(
            "SynchronousCondenser", "c";
            name = "sc", available = true, bus = Dict("value" => "b"), rating = 1.0,
            reactive_power = 0.3, base_power = 50.0,
        )
        out = only(PSU.translate_component(raw, ctx))
        @test out.reactive_power_setpoint == 0.3
        @test isempty(rep.unmapped_fields)
    end

    @testset "ACBus: magnitude is a setpoint only where a device regulates" begin
        ctx, rep = _setpoint_ctx("pv", "pq")
        base = Dict(
            :name => "b", :number => 1, :available => true, :angle => 0.2,
            :magnitude => 1.02,
        )
        pv = _setpoint_raw("ACBus", "pv"; bustype = "PV", base...)
        pq = _setpoint_raw("ACBus", "pq"; bustype = "PQ", base...)
        out_pv = only(PSU.translate_component(pv, ctx))
        out_pq = only(PSU.translate_component(pq, ctx))
        @test out_pv.voltage_setpoint == 1.02
        @test typeof(out_pq.voltage_setpoint) !== Float64
        @test isempty(rep.unmapped_fields)
    end

    @testset "DCBus: pu values become kV" begin
        base = Dict(
            :name => "d", :number => 9, :available => true, :magnitude => 1.0,
            :base_voltage => 300.0, :voltage_limits => Dict("min" => 0.9, "max" => 1.1),
        )
        ctx, rep = _setpoint_ctx("held", "free"; regulated = Set(["held"]))
        held = only(PSU.translate_component(_setpoint_raw("DCBus", "held"; base...), ctx))
        free = only(PSU.translate_component(_setpoint_raw("DCBus", "free"; base...), ctx))
        @test held.voltage_setpoint == 300.0
        @test typeof(free.voltage_setpoint) !== Float64
        @test held.voltage_limits.min ≈ 270.0
        @test held.voltage_limits.max ≈ 330.0
        @test isempty(rep.unmapped_fields)

        ctx2, _ = _setpoint_ctx("nobase")
        nobase = _setpoint_raw(
            "DCBus", "nobase"; name = "d", number = 1, available = true,
            base_voltage = nothing, voltage_limits = Dict("min" => 0.9, "max" => 1.1),
        )
        @test_throws PSU.Psy5FormatError PSU.translate_component(nobase, ctx2)
    end

    @testset "AreaInterchange: active_power_flow becomes scheduled_transfer" begin
        ctx, rep = _setpoint_ctx("ai", "a1", "a2")
        raw = _setpoint_raw(
            "AreaInterchange", "ai";
            name = "i", available = true, active_power_flow = 0.5,
            from_area = Dict("value" => "a1"), to_area = Dict("value" => "a2"),
            flow_limits = Dict("from_to" => 1.0, "to_from" => 1.0),
        )
        out = only(PSU.translate_component(raw, ctx))
        @test out.scheduled_transfer == 0.5
        @test isempty(rep.unmapped_fields)
    end

    @testset "InterconnectingConverter: setpoints follow the control modes" begin
        base = Dict(
            :name => "ipc", :available => true, :bus => Dict("value" => "b"),
            :dc_bus => Dict("value" => "d"), :rating => 1.0, :base_power => 100.0,
            :active_power_limits => Dict("min" => 0.0, "max" => 1.0),
            :active_power => 0.4, :dc_current => 0.1,
            :ac_control => "AC_REACTIVE_POWER",
            :ac_setpoint => 0.95,
        )
        ctx, rep = _setpoint_ctx("p", "b", "d")
        power = only(
            PSU.translate_component(
                _setpoint_raw(
                    "InterconnectingConverter", "p";
                    dc_control = "DC_POWER", dc_setpoint = 0.4, base...,
                ),
                ctx,
            ),
        )
        @test power.dc_power_setpoint == 0.4
        @test power.power_factor_setpoint == 0.95
        @test string(power.ac_control) == "AC_POWER_FACTOR"
        @test isempty(rep.unmapped_fields)

        ctx2, rep2 = _setpoint_ctx("p2", "b", "d")
        PSU.translate_component(
            _setpoint_raw(
                "InterconnectingConverter", "p2";
                dc_control = "DC_VOLTAGE", dc_setpoint = 1.0, base...,
            ),
            ctx2,
        )
        @test rep2.unmapped_fields[("InterconnectingConverter", "dc_setpoint")] == 1
    end

    @testset "FuelCurve becomes EnergyInputCurve with FUEL and unit strings" begin
        led = PSU.Ledger()
        rep = PSU.ConversionReport()
        curve = Dict{String, Any}(
            "__metadata__" => Dict("type" => "FuelCurve"),
            "fuel_cost" => 2.5,
            "power_units" => "NATURAL_UNITS",
        )
        out = PSU.translate_value(curve, led, rep)
        @test out["__metadata__"]["type"] == "EnergyInputCurve"
        @test out["variable_cost_type"] == "ENERGY_INPUT"
        @test out["energy_input_type"] == "FUEL"
        @test out["energy_input_cost"] == 2.5
        @test out["energy_input_units"] == "MMBtu"
        @test out["energy_input_cost_units"] == "USD/MMBtu"
    end

    @testset "HybridSystem becomes a HybridPowerPlant and PlantAssociation rows" begin
        components = Any[
            _setpoint_raw(
                "HybridSystem", "h";
                name = "hyb", available = true, status = true, active_power = 1.0,
                reactive_power = 0.0, base_power = 200.0,
                bus = Dict("value" => "b"),
                thermal_unit = Dict("value" => "m1"),
                renewable_unit = Dict("value" => "m2"),
                storage = nothing, electric_load = nothing,
                interconnection_rating = 0.5,
                output_active_power_limits = Dict("min" => 0.0, "max" => 0.25),
                interconnection_impedance = Dict("real" => 0.0, "imag" => 0.0),
                dynamic_injector = nothing, services = Any[],
            ),
            _setpoint_raw(
                "ACBus", "b"; name = "bus", number = 1, available = true, bustype = "PQ",
            ),
        ]
        masked = Any[
            _setpoint_raw(
                "SynchronousCondenser", "m1";
                name = "m1", available = true, bus = Dict("value" => "b"), rating = 1.0,
                reactive_power = 0.0, base_power = 50.0,
            ),
            _setpoint_raw(
                "SynchronousCondenser", "m2";
                name = "m2", available = true, bus = Dict("value" => "b"), rating = 1.0,
                reactive_power = 0.0, base_power = 50.0,
            ),
        ]
        raw = Dict{String, Any}(
            "data" => Dict{String, Any}(
                "components" => components, "masked_components" => masked,
            ),
            "units_settings" => Dict("base_value" => 100.0),
            "frequency" => 60.0,
            "metadata" =>
                Dict{String, Any}("name" => nothing, "description" => nothing),
            "data_format_version" => "5.0.0",
        )
        report = PSU.ConversionReport()
        doc, ledger = PSU.build_document(PSU.Psy5Case(raw, "hybrid", nothing), report)
        plant = only(doc.supplemental_attributes)
        @test typeof(plant) === PSU.POOM.HybridPowerPlant
        @test plant.interconnection_rating == 100.0
        @test plant.output_active_power_limits.max == 50.0
        @test length(doc.plant_associations) == 2
        @test all(a -> a.plant_id == plant.id && a.group_index == 1, doc.plant_associations)
        @test length(doc.supplemental_attribute_associations) == 2
        @test isempty(report.unmapped_fields)
        @test PSU.is_skipped(ledger, "h")
        PSU.PCOM.validate_document(doc)
    end
end
