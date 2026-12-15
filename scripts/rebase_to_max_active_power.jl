# Convert a PSY5 system, then put each scaled device on a base equal to its max active power.
#
#   julia --project=<env with PowerSystemsUpdater and PSY6> \
#       scripts/rebase_to_max_active_power.jl in_psy5.json out.sns
#
# Not part of the package: PSU converts data as it is and never changes a device's base. This
# script is for users who want PSY5's storage back. PSY5 stored one normalized profile, shared
# by every device with the same shape, and multiplied it by `max_active_power` at read. Plain
# `convert_system` multiplies each profile by max_active_power / base_power, so devices with
# different ratings no longer share arrays.
#
# Here, a device whose profiles PSY5 scaled by `get_max_active_power` and whose base can change
# is rebased in PSY6 to base_power = max_active_power (MVA), with `rebase_component!`. Every
# natural-unit field is unchanged. Its series are written with the factor divided by
# max_active_power (CU), which is exactly 1.0 for active power. The PSY5 arrays are therefore
# stored byte for byte and stay shared. Reactive power series get Qmax / Pmax.
#
# Skipped devices keep the plain conversion: storage and hybrids (their profiles do not scale
# by max_active_power), devices with a dynamic model or a component-base cost curve (PSY6
# cannot rebase them), and devices with no max_active_power.
using PowerSystemsUpdater, PowerSystems
const PSU = PowerSystemsUpdater

src, out = ARGS
const SKIP_TYPES = ("HybridSystem", "EnergyReservoirStorage", "GenericBattery", "BatteryEMS")

# (PSY5 type, name) => (max_active_power in CU, base_power in MVA). Names are unique only
# within a type.
const REBASED = Dict{Tuple{String, String}, Tuple{Float64, Float64}}()

_has_device_base_curve(x) = false
_has_device_base_curve(x::AbstractVector) = any(_has_device_base_curve, x)
_has_device_base_curve(x::AbstractDict) =
    get(x, "power_units", nothing) == "DEVICE_BASE" || any(_has_device_base_curve, values(x))

function _pmax(raw::AbstractDict, system_base::Float64)
    PSU.component_type(raw) in SKIP_TYPES && return nothing
    isnothing(get(raw, "dynamic_injector", nothing)) || return nothing
    _has_device_base_curve(get(raw, "operation_cost", nothing)) && return nothing
    base = get(raw, "base_power", nothing)
    base isa Real && isfinite(base) && base > 0 || return nothing
    pmax = PSU._factor(PSU.MaxActivePower(), raw, system_base)
    isfinite(pmax) && pmax > 0 && !isone(pmax) || return nothing
    REBASED[(PSU.component_type(raw), raw["name"])] = (pmax, Float64(base))
    return pmax
end

# More specific than PSU's `scale_factor(::Psy5Multiplier, ...)`, so these win for the two
# multipliers that a rebase changes. ponytail: hooks a PSU internal; breaks if PSU renames
# `scale_factor` or `_factor` (the check below fails loudly).
for M in (PSU.MaxActivePower, PSU.MaxReactivePower)
    @eval function PSU.scale_factor(m::$M, raw::AbstractDict, system_base::Float64)
        factor = PSU._factor(m, raw, system_base)
        isfinite(factor) || throw(PSU.Psy5FormatError("no scaling factor for $(raw["name"])"))
        pmax = _pmax(raw, system_base)
        return isnothing(pmax) ? factor : factor / pmax
    end
end

mktempdir() do tmp
    result = PSU.convert_system(src, tmp)
    show(stdout, MIME("text/plain"), result.report)
    println()
    sys = from_file(tmp)
    for ((type, name), (pmax, base)) in REBASED
        # A device type PSY6 renamed fails here rather than going unrebased.
        c = get_component(getproperty(PowerSystems, Symbol(type)), sys, name)
        isnothing(c) && error("$type $name: not in the converted system")
        rebase_component!(c, pmax * base; keep_time_series = true)
        # The natural-unit max_active_power must be what PSY5 had.
        isapprox(get_max_active_power(c, u"MW"), pmax * base; rtol = 1e-9) ||
            error("$name: max_active_power changed in the rebase")
    end
    println("rebased $(length(REBASED)) devices to base_power = max_active_power")
    to_file(sys, out; force = true)
    println("wrote $out")
end
