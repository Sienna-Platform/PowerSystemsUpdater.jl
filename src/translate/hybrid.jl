# PSY6 has no `HybridSystem` component. A `HybridPowerPlant` attribute carries the interconnection
# data, and the member units are ordinary components that the plant lists in `PlantAssociation`
# rows. `translate_component` still runs the skipped-reference check for a `HybridSystem`, so a
# plant with a skipped member is recorded as a cascaded skip. The attribute itself comes from
# `add_hybrid_power_plants!`, after every component has an id in the document.
translate(::Val{:HybridSystem}, ::AbstractDict, ::TranslationContext) = ICOM.APIModel[]

const HYBRID_MEMBER_FIELDS = ("thermal_unit", "renewable_unit", "storage", "electric_load")

"""
PSY5 `HybridSystem` fields that `add_hybrid_power_plants!` places on the attribute, links as
a member, or drops as solved state or initial condition (`status`, `active_power`,
`reactive_power`). `_record_hybrid_losses!` reports `interconnection_impedance` and
`dynamic_injector` only when they hold data.
"""
const HYBRID_CONSUMED_FIELDS = Set(
    vcat(
        [
            "name", "bus", "base_power", "operation_cost", "interconnection_rating",
            "input_active_power_limits", "output_active_power_limits",
            "reactive_power_limits", "interconnection_efficiency", "status",
            "active_power", "reactive_power", "available", "interconnection_impedance",
            "dynamic_injector",
        ],
        collect(HYBRID_MEMBER_FIELDS),
    ),
)

_to_natural(::Nothing, ::Real) = nothing
_to_natural(value::Real, base_power::Real) = value * base_power

function _to_natural(limits::AbstractDict, base_power::Real)
    return Dict{String, Any}(
        "min" => limits["min"] * base_power,
        "max" => limits["max"] * base_power,
    )
end

"""
Findings for PSY5 `HybridSystem` data with no PSY6 destination. The interconnection impedance,
a dynamic injector, and `available = false` matter only when set. Services cannot attach
because PSY6 has no hybrid component to carry a `ServiceAssociation`.
"""
function _record_hybrid_losses!(raw::AbstractDict, ctx::TranslationContext)
    impedance = get(raw, "interconnection_impedance", nothing)
    if !isnothing(impedance) && !(iszero(impedance["real"]) && iszero(impedance["imag"]))
        record_unmapped_field!(ctx.report, "HybridSystem", "interconnection_impedance")
    end
    if get(raw, "available", true) === false
        record_unmapped_field!(ctx.report, "HybridSystem", "available")
    end
    if !isnothing(get(raw, "dynamic_injector", nothing))
        record_unmapped_field!(ctx.report, "HybridSystem", "dynamic_injector")
    end
    if !isempty(get(raw, "services", Any[]))
        record_unmapped_field!(ctx.report, "HybridSystem", "services")
    end
    for key in keys(raw)
        if !(key in PSY5_INTERNAL_FIELDS || key in HYBRID_CONSUMED_FIELDS)
            record_unmapped_field!(ctx.report, "HybridSystem", key)
        end
    end
    return nothing
end

_device_base_curve(::Any) = false
_device_base_curve(value::AbstractString) = value == "DEVICE_BASE"
_device_base_curve(values::AbstractVector) = any(_device_base_curve, values)

_device_base_curve(dict::AbstractDict) = any(_device_base_curve, values(dict))

"""
The `HybridPowerPlant` for one PSY5 `HybridSystem`. PSY5 stores the interconnection ratings
and limits in per unit of the hybrid's `base_power`. The attribute stores them in MVA, MW, and
MVAr, so they convert here.
"""
function _hybrid_power_plant(raw::AbstractDict, plant_id::Int, ctx::TranslationContext)
    base_power = base_power_for(raw, ctx.system_base)
    if _device_base_curve(get(raw, "operation_cost", nothing))
        throw(
            Psy5FormatError(
                "HybridSystem \"$(raw["name"])\": operation_cost has a curve in DEVICE_BASE " *
                "power units, which the HybridPowerPlant cost cannot carry",
            ),
        )
    end
    source = Dict{String, Any}(
        "__metadata__" => raw["__metadata__"],
        "name" => raw["name"],
        "bus" => raw["bus"],
        "operation_cost" => get(raw, "operation_cost", nothing),
        "interconnection_efficiency" => get(raw, "interconnection_efficiency", nothing),
    )
    for field in (
        "interconnection_rating", "input_active_power_limits",
        "output_active_power_limits", "reactive_power_limits",
    )
        source[field] = _to_natural(get(raw, field, nothing), base_power)
    end
    kwargs = build_kwargs(
        POOM.HybridPowerPlant,
        source,
        ctx.ledger,
        ctx.report;
        extra = Dict{Symbol, Any}(:id => plant_id),
    )
    return POOM.HybridPowerPlant(; kwargs...)
end

function _hybrid_member_ids(raw::AbstractDict, ctx::TranslationContext)
    ids = Int[]
    for field in HYBRID_MEMBER_FIELDS
        reference = get(raw, field, nothing)
        if !isnothing(reference)
            push!(ids, lookup_id(ctx.ledger, reference_uuid(reference)))
        end
    end
    return ids
end

"""
Add one `HybridPowerPlant` attribute for every PSY5 `HybridSystem` that translated.

The attribute takes the id of the `HybridSystem`. Each member unit gets an attribute
association row and a `PlantAssociation` row with `group_index` 1, the one point of common
coupling. Afterwards the `HybridSystem` is marked skipped in the ledger, because it is not a
component in the document: its time series and its own references cascade as skips.
"""
function add_hybrid_power_plants!(
    doc::PCOM.SystemDocument,
    case::Psy5Case,
    ctx::TranslationContext,
)
    for raw in components(case)
        if component_type(raw) != "HybridSystem"
            continue
        end
        uuid = component_uuid(raw)
        if is_skipped(ctx.ledger, uuid)
            continue
        end
        name = raw["name"]
        members = _hybrid_member_ids(raw, ctx)
        if isempty(members)
            throw(Psy5FormatError("HybridSystem \"$name\" has no subcomponent"))
        end
        plant_id = lookup_id(ctx.ledger, uuid)
        plant = _hybrid_power_plant(raw, plant_id, ctx)
        _record_hybrid_losses!(raw, ctx)
        PCOM.add_supplemental_attribute!(doc, plant, first(members))
        for member in Iterators.drop(members, 1)
            _add_supplemental_association!(
                doc, plant_id, member, doc.component_types_by_id[member], "HybridPowerPlant",
            )
        end
        for member in members
            PCOM.add_plant_association!(
                doc,
                POOM.PlantAssociation(;
                    plant_id = plant_id,
                    entity_id = member,
                    group_index = 1,
                ),
            )
        end
        mark_skipped!(ctx.ledger, uuid, "carried as a HybridPowerPlant attribute")
    end
    return nothing
end
