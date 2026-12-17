struct TranslationContext
    ledger::Ledger
    report::ConversionReport
    system_base::Float64
    regulated_dc_buses::Set{String}
end

const DC_VOLTAGE_CONTROL_MODES = Set(["DC_VOLTAGE", "DC_VOLTAGE_DROOP"])

"""
UUIDs of the DC buses whose voltage an `InterconnectingConverter` holds. PSY6 stores the
target on the bus, so the bus translation needs this set.
"""
function regulated_dc_buses(case::Psy5Case)
    buses = Set{String}()
    for raw in components(case)
        if component_type(raw) == "InterconnectingConverter" &&
           raw["dc_control"] in DC_VOLTAGE_CONTROL_MODES
            push!(buses, reference_uuid(raw["dc_bus"]))
        end
    end
    return buses
end

function TranslationContext(ledger::Ledger, report::ConversionReport, system_base::Real)
    return TranslationContext(ledger, report, Float64(system_base), Set{String}())
end

"""
PSY5 type names that map onto an identically named PSY6 model. Everything else needs a
bespoke `translate` method.
"""
const DIRECT_TYPES = (
    :Area, :AreaInterchange, :EnergyReservoirStorage, :HydroDispatch,
    :HydroTurbine, :InterruptiblePowerLoad, :Line, :LoadZone,
    :MotorLoad, :PowerLoad, :RenewableDispatch, :RenewableNonDispatch,
    :Source, :StandardLoad, :SynchronousCondenser, :ThermalMultiStart, :ThermalStandard,
)

"""
Translate one PSY5 component into zero or more PSY6 models.

Zero models means the component was skipped; the reason is already recorded on the report
and the ledger.
"""
function translate_component(raw::AbstractDict, ctx::TranslationContext)
    type_name = component_type(raw)
    if !has_translator(type_name)
        return translate(Val(Symbol(type_name)), raw, ctx)
    end
    uuid = component_uuid(raw)
    if references_skipped(raw, ctx.ledger)
        mark_skipped!(ctx.ledger, uuid, "references a skipped component")
        record_cascaded_skip!(ctx.report, type_name)
        return ICOM.APIModel[]
    end
    return translate(Val(Symbol(type_name)), raw, ctx)
end

"""
Fallback for a PSY5 type with no PSY6 counterpart: skip, record, continue.
"""
function translate(::Val{S}, raw::AbstractDict, ctx::TranslationContext) where {S}
    record_unmapped_type!(ctx.report, string(S))
    mark_skipped!(ctx.ledger, component_uuid(raw), "no PSY6 model for $(S)")
    return ICOM.APIModel[]
end

"""
PSY5 fields that hold a solved value or an initial condition. A PSY6 input record does not
store them (a bus angle, a branch flow, a converter current), and nothing in PSY6 receives
them, so `_with_psy6_fields` drops them without a report entry.
"""
const PSY5_SOLVED_FIELDS = Dict{String, Set{String}}(
    "ACBus" => Set(["angle"]),
    "InterconnectingConverter" => Set(["active_power", "dc_current"]),
    "Line" => Set(["active_power_flow", "reactive_power_flow"]),
    "MonitoredLine" => Set(["active_power_flow", "reactive_power_flow"]),
    "TwoTerminalLCCLine" =>
        Set(["active_power_flow", "inverter_extinction_angle", "rectifier_delay_angle"]),
    "TwoTerminalVSCLine" => Set(["active_power_flow", "dc_current"]),
)

const _GENERATOR_SETPOINTS = Dict(
    "active_power" => "active_power_setpoint",
    "reactive_power" => "reactive_power_setpoint",
)

const _RENEWABLE_SETPOINTS = merge(
    _GENERATOR_SETPOINTS,
    Dict("power_factor" => "power_factor_setpoint"),
)

"""
PSY5 field name to the PSY6 setpoint field that now holds the value. PSY5 stores the dispatch
or the last solved value; PSY6 stores the value a solve starts from or holds.
"""
const PSY5_SETPOINT_FIELDS = Dict{String, Dict{String, String}}(
    "AreaInterchange" => Dict("active_power_flow" => "scheduled_transfer"),
    "EnergyReservoirStorage" => _GENERATOR_SETPOINTS,
    "HydroDispatch" => _GENERATOR_SETPOINTS,
    "HydroPumpTurbine" => merge(
        _GENERATOR_SETPOINTS,
        Dict("active_power_pump" => "active_power_pump_setpoint"),
    ),
    "HydroTurbine" => _GENERATOR_SETPOINTS,
    "RenewableDispatch" => _RENEWABLE_SETPOINTS,
    "RenewableNonDispatch" => _RENEWABLE_SETPOINTS,
    "Source" => _GENERATOR_SETPOINTS,
    "SynchronousCondenser" => Dict("reactive_power" => "reactive_power_setpoint"),
    "ThermalMultiStart" => _GENERATOR_SETPOINTS,
    "ThermalStandard" => _GENERATOR_SETPOINTS,
    "TwoTerminalGenericHVDCLine" =>
        Dict("active_power_flow" => "active_power_setpoint"),
    "TwoTerminalVSCLine" => Dict(
        "reactive_power_from" => "reactive_power_setpoint_from",
        "reactive_power_to" => "reactive_power_setpoint_to",
    ),
)

const _NO_FIELDS = Set{String}()
const _NO_RENAMES = Dict{String, String}()

"""
`raw` without its PSY5 solved fields and with PSY5 solved values moved to their PSY6 setpoint
fields. Returns `raw` itself when its type has neither.
"""
function _with_psy6_fields(raw::AbstractDict)
    type_name = component_type(raw)
    solved = get(PSY5_SOLVED_FIELDS, type_name, _NO_FIELDS)
    renames = get(PSY5_SETPOINT_FIELDS, type_name, _NO_RENAMES)
    if isempty(solved) && isempty(renames)
        return raw
    end
    converted = Dict{String, Any}()
    for (key, value) in raw
        if key in solved
            continue
        end
        converted[get(renames, key, key)] = value
    end
    return converted
end

"""
Build a single PSY6 model of type `T` by copying fields by name.
"""
function direct_translate(
    ::Type{T},
    source::AbstractDict,
    ctx::TranslationContext,
) where {T <: ICOM.APIModel}
    raw = _with_psy6_fields(source)
    id = lookup_id(ctx.ledger, component_uuid(raw))
    extra = Dict{Symbol, Any}(:id => id)
    if :base_power in fieldnames(T)
        extra[:base_power] = base_power_for(raw, ctx.system_base)
    end
    if :power_units in fieldnames(T)
        extra[:power_units] = "COMPONENT_BASE"
    end
    kwargs = build_kwargs(T, raw, ctx.ledger, ctx.report; extra = extra)
    return ICOM.APIModel[T(; kwargs...)]
end

"""
The OpenAPI model type named `name`, from whichever model package defines it.
"""
function openapi_type(name::Symbol)
    for mod in (PCOM, POOM, ITSOM, ICOM)
        if isdefined(mod, name)
            return getfield(mod, name)
        end
    end
    error("no OpenAPI model package defines $(name)")
end

for name in DIRECT_TYPES
    @eval function translate(
        ::Val{$(QuoteNode(name))},
        raw::AbstractDict,
        ctx::TranslationContext,
    )
        return direct_translate($(openapi_type(name)), raw, ctx)
    end
end

const REGULATED_BUS_TYPES = Set(["PV", "REF", "SLACK"])

# PSY6 `ACBus.voltage_setpoint` is the only bus voltage input. PSY5 stores the solved
# `magnitude` on every bus. A `PV`, `REF`, or `SLACK` bus has a device that regulates it, so its
# `magnitude` becomes the setpoint. A `PQ` or `ISOLATED` bus has no regulating device, so its
# solved `magnitude` is dropped.
function translate(::Val{:ACBus}, raw::AbstractDict, ctx::TranslationContext)
    converted = copy(raw)
    magnitude = pop!(converted, "magnitude", nothing)
    if get(raw, "bustype", "PQ") in REGULATED_BUS_TYPES && !isnothing(magnitude)
        converted["voltage_setpoint"] = magnitude
    end
    return direct_translate(PCOM.ACBus, converted, ctx)
end

_dc_bus_kv(::Nothing, value, name::AbstractString) = throw(
    Psy5FormatError(
        "DCBus \"$name\": PSY5 stores DC voltage in per unit of base_voltage, which is " *
        "null; PSY6 stores kV",
    ),
)
_dc_bus_kv(base_voltage::Real, value::Real, ::AbstractString) = value * base_voltage

function _dc_bus_limits_kv(::Nothing, ::Any, ::AbstractString)
    return nothing
end

function _dc_bus_limits_kv(limits::AbstractDict, base_voltage, name::AbstractString)
    return Dict{String, Any}(
        "min" => _dc_bus_kv(base_voltage, limits["min"], name),
        "max" => _dc_bus_kv(base_voltage, limits["max"], name),
    )
end

# PSY6 stores `DCBus.voltage_limits` and `voltage_setpoint` in kV. PSY5 stores both in per
# unit of `base_voltage` and stores the solved voltage as `magnitude`. The setpoint is the
# `magnitude` when an `InterconnectingConverter` holds the DC voltage of the bus
# (`TranslationContext.regulated_dc_buses`) and is unset otherwise. A bus with no
# `base_voltage` cannot convert to kV, so a bus with limits or a held voltage raises an error.
function translate(::Val{:DCBus}, raw::AbstractDict, ctx::TranslationContext)
    converted = copy(raw)
    name = string(get(raw, "name", "<unnamed>"))
    base_voltage = get(raw, "base_voltage", nothing)
    magnitude = pop!(converted, "magnitude", nothing)
    if component_uuid(raw) in ctx.regulated_dc_buses && !isnothing(magnitude)
        converted["voltage_setpoint"] = _dc_bus_kv(base_voltage, magnitude, name)
    end
    converted["voltage_limits"] =
        _dc_bus_limits_kv(get(raw, "voltage_limits", nothing), base_voltage, name)
    return direct_translate(PCOM.DCBus, converted, ctx)
end

# The cable exception, and the one type this translator cannot convert. PSY6 anchors
# TModelHVDCLine's per-unit `r`/`l`/`c` on a required `base_current` (A) and gives it no
# `base_power` at all; PSY5 records no current base anywhere on the type, and
# `Operations/Branch/TModelHVDCLine.json` documents no default to fall back on. Nothing here
# can be derived from the owning system either — the system base is a power, not a current.
# Stamping a placeholder would mis-scale every per-unit field on the cable with no error, so
# this throws instead. `KNOWN_CONVERSION_GAPS` in test/test_corpus.jl records the corpus
# systems this takes out.
function translate(::Val{:TModelHVDCLine}, raw::AbstractDict, ::TranslationContext)
    throw(
        Psy5FormatError(
            "TModelHVDCLine $(get(raw, "name", "<unnamed>")) has no base_current; PSY6 " *
            "requires one (A) to per-unitize r/l/c and PSY5 records no current base",
        ),
    )
end

# PSY5 spells Arc's endpoints `from`/`to`; PSY6 names them `from_id`/`to_id`. Renaming
# before `direct_translate`'s generic field copy routes them through the ordinary
# reference-resolution path (`translate_value` -> `lookup_id`) instead of recording two
# unmapped fields and dropping Arc's topology. No docstring here: any docstring after the
# `@eval` loop above makes Documenter's autodocs report a duplicate-docs error, the same
# reason `translate/reserves.jl`'s dispatch methods carry only comments.
function translate(::Val{:Arc}, raw::AbstractDict, ctx::TranslationContext)
    renamed = copy(raw)
    renamed["from_id"] = pop!(renamed, "from")
    renamed["to_id"] = pop!(renamed, "to")
    return direct_translate(PCOM.Arc, renamed, ctx)
end

# PSY5 spells FixedAdmittance's admittance field `Y`; the PSY6 schema property is also `Y`,
# but the generated Julia struct field is the lowercased `y` (the generator lowercases an
# all-uppercase property name). `build_kwargs` matches PSY5 keys against `fieldnames(T)`, so
# the raw `Y` key never matches `:y` and is recorded as unmapped instead of filling the
# required field. Renaming before `direct_translate`'s generic field copy fixes that.
function translate(::Val{:FixedAdmittance}, raw::AbstractDict, ctx::TranslationContext)
    renamed = copy(raw)
    renamed["y"] = pop!(renamed, "Y")
    return direct_translate(POOM.FixedAdmittance, renamed, ctx)
end

# PSY5 stores a device's loss coefficients as a bare curve (`InputOutputCurve` or
# `IncrementalCurve`); PSY6 wraps it in a `LossCurve` (`power_units` + `value_curve`). PSY5
# has no field for `power_units` here — the natural-units default the schema documents. The
# field carrying it is spelled differently per type (`loss` on the two-terminal HVDC lines,
# `loss_function` on `InterconnectingConverter`, `converter_loss_from`/`converter_loss_to` on
# `TwoTerminalVSCLine`), so every known name is checked; no type declares more than one of
# them. Wrapping before `direct_translate`'s generic field copy leaves the curve itself
# untranslated so `build_kwargs`'s own call to `translate_value` on the wrapped dict gives it
# its discriminator exactly once, the same reasoning `_promote_market_bid_cost_scalar` follows.
const LOSS_CURVE_FIELDS =
    Set(["loss", "loss_function", "converter_loss_from", "converter_loss_to"])

function _wrap_loss_curves(raw::AbstractDict)
    renamed = raw
    for field in LOSS_CURVE_FIELDS
        value = get(raw, field, nothing)
        if !isnothing(value)
            if renamed === raw
                renamed = copy(raw)
            end
            renamed[field] =
                Dict{String, Any}("power_units" => "NATURAL_UNITS", "value_curve" => value)
        end
    end
    return renamed
end

"""
PSY6 requires `rating` on the generic and LCC HVDC lines and has no `active_power_limits_from`
or `active_power_limits_to`. PSY5 has the limits only, so `rating` becomes the largest
absolute limit at either end. `TwoTerminalVSCLine` already carries `rating` in PSY5.
"""
_with_transfer_rating(::Val, raw::AbstractDict) = raw

function _transfer_rating(raw::AbstractDict)
    return maximum(
        abs(raw[field][bound]) for
        field in ("active_power_limits_from", "active_power_limits_to")
        for bound in ("min", "max")
    )
end

for name in (:TwoTerminalGenericHVDCLine, :TwoTerminalLCCLine)
    @eval function _with_transfer_rating(::Val{$(QuoteNode(name))}, raw::AbstractDict)
        rated = copy(raw)
        rated["rating"] = _transfer_rating(raw)
        return rated
    end
end

const CONVERTER_DC_SETPOINT_FIELDS = Dict(
    "DC_POWER" => "dc_power_setpoint",
    "DC_VOLTAGE" => "dc_voltage_setpoint",
    "DC_VOLTAGE_DROOP" => "dc_voltage_setpoint",
)

const CONVERTER_AC_CONTROL_MODES = Dict("AC_REACTIVE_POWER" => "AC_POWER_FACTOR")

const CONVERTER_AC_SETPOINT_FIELDS = Dict("AC_REACTIVE_POWER" => "power_factor_setpoint")

function _setpoint_field(table::AbstractDict, control::AbstractString, name::AbstractString)
    if !haskey(table, control)
        throw(
            Psy5FormatError(
                "converter \"$name\": no setpoint field for control mode $control",
            ),
        )
    end
    return table[control]
end

_dc_setpoint_value(::Val{:dc_power_setpoint}, value, ::Real, ::AbstractString) = value

function _dc_setpoint_value(
    ::Val{:dc_voltage_setpoint},
    value,
    rated_dc_voltage::Real,
    name::AbstractString,
)
    if iszero(rated_dc_voltage)
        throw(
            Psy5FormatError(
                "converter \"$name\": dc_setpoint is per unit of rated_dc_voltage, which is 0.0",
            ),
        )
    end
    return value * rated_dc_voltage
end

"""
PSY5 holds one `dc_setpoint` and one `ac_setpoint` per converter side, read according to the
control mode. PSY6 has one field per controlled quantity. PSY5 `AC_REACTIVE_POWER` is a fixed
power factor, so it becomes `AC_POWER_FACTOR`. The DC voltage setpoint is per unit
of `rated_dc_voltage` in PSY5 and kV in PSY6. `suffix` is `"_from"` or `"_to"`.

`remote_bus_control` is a bus number in PSY5 and a bus id in PSY6. Only zero converts. An
`AC_VOLTAGE` setpoint belongs to `ACBus.voltage_setpoint` in PSY6, so it raises an error.
"""
function _split_converter_setpoints(raw::AbstractDict, suffix::AbstractString)
    name = string(get(raw, "name", "<unnamed>"))
    converted = copy(raw)
    dc_field = _setpoint_field(
        CONVERTER_DC_SETPOINT_FIELDS,
        raw["dc_control$suffix"],
        name,
    )
    dc_value = pop!(converted, "dc_setpoint$suffix")
    converted[dc_field * suffix] = _dc_setpoint_value(
        Val(Symbol(dc_field)),
        dc_value,
        get(raw, "rated_dc_voltage", 0.0),
        name,
    )
    ac_field = _setpoint_field(
        CONVERTER_AC_SETPOINT_FIELDS,
        raw["ac_control$suffix"],
        name,
    )
    converted["ac_control$suffix"] = CONVERTER_AC_CONTROL_MODES[raw["ac_control$suffix"]]
    converted[ac_field * suffix] = pop!(converted, "ac_setpoint$suffix")
    remote = pop!(converted, "remote_bus_control$suffix", 0)
    if !iszero(remote)
        throw(
            Psy5FormatError(
                "converter \"$name\": remote_bus_control$suffix=$remote has no conversion " *
                "to remote_regulated_bus$suffix",
            ),
        )
    end
    return converted
end

_with_converter_setpoints(::Val, raw::AbstractDict) = raw

"""
PSY5 `InterconnectingConverter` holds one `dc_setpoint` and one `ac_setpoint`, read according
to its control modes. In `DC_POWER` mode `dc_setpoint` is the active-power order. In the DC
voltage modes the target is `DCBus.voltage_setpoint` of the DC bus in PSY6, which the bus
translation sets, so `dc_setpoint` stays unmoved and the report records it. `ac_setpoint`
follows the same table as the VSC terminals; an `AC_VOLTAGE` value stays unmoved for the same
reason and the report records it.
"""
_move_dc_setpoint!(::Val, ::AbstractDict) = nothing

function _move_dc_setpoint!(::Val{:DC_POWER}, converted::AbstractDict)
    converted["dc_power_setpoint"] = pop!(converted, "dc_setpoint")
    return nothing
end

_move_ac_setpoint!(::Val, ::AbstractDict) = nothing

function _move_ac_setpoint!(::Val{:AC_REACTIVE_POWER}, converted::AbstractDict)
    converted["ac_control"] = "AC_POWER_FACTOR"
    converted["power_factor_setpoint"] = pop!(converted, "ac_setpoint")
    return nothing
end

function _with_converter_setpoints(
    ::Val{:InterconnectingConverter},
    raw::AbstractDict,
)
    converted = copy(raw)
    _move_dc_setpoint!(Val(Symbol(raw["dc_control"])), converted)
    _move_ac_setpoint!(Val(Symbol(raw["ac_control"])), converted)
    return converted
end

function _with_converter_setpoints(::Val{:TwoTerminalVSCLine}, raw::AbstractDict)
    return _split_converter_setpoints(_split_converter_setpoints(raw, "_from"), "_to")
end

for name in
    (:TwoTerminalGenericHVDCLine, :TwoTerminalLCCLine, :TwoTerminalVSCLine,
    :InterconnectingConverter)
    @eval function translate(
        ::Val{$(QuoteNode(name))},
        raw::AbstractDict,
        ctx::TranslationContext,
    )
        return direct_translate(
            $(openapi_type(name)),
            _with_converter_setpoints(
                Val($(QuoteNode(name))),
                _with_transfer_rating(Val($(QuoteNode(name))), _wrap_loss_curves(raw)),
            ),
            ctx,
        )
    end
end

# PSY5 spells the pumped-storage unit's pump/generate/idle mode `status`
# (`"PUMP"`/`"GEN"`/`"OFF"`); PSY6 calls that field `operating_mode` and reserves `status` for
# the ordinary on/off `OperationalStates` every other committable device uses. Renaming
# before `direct_translate`'s generic field copy routes the PSY5 value onto its real PSY6
# field instead of failing `OperationalStates`' enum validation; PSY6 `status` is left unset
# and takes the schema's own `"OFFLINE"` default, since PSY5 has no separate on/off flag here.
function translate(::Val{:HydroPumpTurbine}, raw::AbstractDict, ctx::TranslationContext)
    renamed = copy(raw)
    if haskey(renamed, "status")
        renamed["operating_mode"] = pop!(renamed, "status")
    end
    return direct_translate(POOM.HydroPumpTurbine, renamed, ctx)
end

# PSY5 spells ExponentialLoad's voltage-dependency exponents with Greek letters `α`/`β`;
# PSY6 spells them ASCII `alpha`/`beta`. Renaming before `direct_translate`'s generic field
# copy routes them through the ordinary field-copy path instead of recording two unmapped
# fields and leaving the required alpha/beta absent.
function translate(::Val{:ExponentialLoad}, raw::AbstractDict, ctx::TranslationContext)
    renamed = copy(raw)
    renamed["alpha"] = pop!(renamed, "α")
    renamed["beta"] = pop!(renamed, "β")
    return direct_translate(POOM.ExponentialLoad, renamed, ctx)
end

const TRANSLATED_TYPES = Set(
    vcat(
        String.(collect(DIRECT_TYPES)),
        [
            "Arc", "ConstantReserve", "VariableReserve",
            "Transformer2W", "TapTransformer", "PhaseShiftingTransformer",
            "Transformer3W", "HydroReservoir", "ExponentialLoad", "FixedAdmittance",
            "ACBus", "DCBus", "HybridSystem",
            "TwoTerminalGenericHVDCLine", "TwoTerminalLCCLine", "TwoTerminalVSCLine",
            "InterconnectingConverter", "HydroPumpTurbine", "TModelHVDCLine",
            "MonitoredLine",
        ],
    ),
)

has_translator(type_name::AbstractString) = String(type_name) in TRANSLATED_TYPES
