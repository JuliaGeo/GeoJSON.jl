# JSON does not expose a public String-buffer size hint. This owned adapter
# delegates all member emission and touches the optional internal hint only
# behind a feature guard. The unwrapped public writer is always callable.
struct SizedGeoJSON{G<:GeoJSONT}
    object::G
    capacity::Int
end
StructUtils.applyeach(st::JSON.JSONStyle, f, x::SizedGeoJSON) =
    StructUtils.applyeach(st, f, getfield(x, :object))
const WRITE_HINT_AVAILABLE = isdefined(JSON, :sizeguess)
@static if WRITE_HINT_AVAILABLE
    JSON.sizeguess(x::SizedGeoJSON) = getfield(x, :capacity)
end

# Hints need only be approximate: JSON still grows its buffer as necessary.
# Count positions without scanning numbers or invoking custom property lowering.
coordinatehint(::Nothing) = 4
coordinatehint(c::Tuple) = 3 + 10 * length(c)
coordinatehint(c::Vector{C}) where {C<:Tuple} = 2 + length(c) * (3 + 10 * fieldcount(C))
coordinatehint(c::Vector) = 2 + sum(x -> coordinatehint(x) + 1, c; init=0)
geometryhint(::Nothing) = 4
@inline function geometryhint(g::AbstractGeometry{D,T}) where {D,T}
    g isa Point{D,T} && return 96 + coordinatehint(getfield(g, :coordinates))
    g isa LineString{D,T} && return 96 + coordinatehint(getfield(g, :coordinates))
    g isa Polygon{D,T} && return 96 + coordinatehint(getfield(g, :coordinates))
    g isa MultiPoint{D,T} && return 96 + coordinatehint(getfield(g, :coordinates))
    g isa MultiLineString{D,T} && return 96 + coordinatehint(getfield(g, :coordinates))
    g isa MultiPolygon{D,T} && return 96 + coordinatehint(getfield(g, :coordinates))
    if g isa GeometryCollection{D,T}
        size = 96
        for child in getfield(g, :geometries); size += geometryhint(child); end
        return size
    end
    512
end
function writehint(fc::FeatureCollection)
    size = 64
    for feature in getfield(fc, :features)
        props = getfield(feature, :properties)
        size += 64 + (props === nothing ? 4 : 32 * length(props)) + geometryhint(getfield(feature, :geometry))
    end
    min(size, 4 * 1024^2)
end

# CoordinateWriteStyle is used only by GeoJSON.write, whose format is fixed.
# Direct JSON.json calls keep JSON's option-aware coordinate writer (pretty,
# float_style, float_precision, custom styles and allownan).
struct CoordinateWriteStyle <: JSON.JSONStyle end
coordinateoutput(st, c) = c
# A Point already fits JSON's small tuple writer; a raw-text buffer costs more
# than it saves. Coordinate arrays amortize that allocation over many positions.
coordinateoutput(::CoordinateWriteStyle, c::Tuple) = c
coordinateoutput(::CoordinateWriteStyle, c::Vector{C}) where {C} = coordinateoutput(C, c)
coordinateoutput(::Type, c) = c
coordinateoutput(::Type{C}, c) where {C<:Tuple} =
    eltype(C) <: Union{Float32,Float64} ? JSON.JSONText(coordtext(c)) : c
coordinateoutput(::Type{Vector{C}}, c) where {C} = coordinateoutput(C, c)

# Ten bytes per number is a useful initial estimate for geographic positions.
# High precision/extreme values grow the same owned buffer before printing; do
# not pay a worst-case float bound for every ordinary coordinate.
coordcapacity(::Type{C}) where {C<:Tuple} = 2 + fieldcount(C) * 11
coordcapacity(c::Tuple) = coordcapacity(typeof(c))
coordcapacity(c::Vector{C}) where {C<:Tuple} = 2 + length(c) * (coordcapacity(C) + 1)
coordcapacity(c::Vector) = 2 + sum(x -> coordcapacity(x) + 1, c; init=0)
@inline function coordinatecapacity!(buf, pos, needed)
    if pos + needed - 1 > length(buf)
        resize!(buf, max(2 * length(buf), pos + needed))
    end
    nothing
end

# String-backed byte vectors let String take ownership after shrinking, avoiding
# a second coordinate-text allocation. This Base helper is internal; absence
# keeps the ordinary Vector path, which is also exercised explicitly in tests.
const STRING_VECTOR_AVAILABLE = isdefined(Base, :StringVector)
coordinatebuffer(n, ::Val{false}) = Vector{UInt8}(undef, n)
@static if STRING_VECTOR_AVAILABLE
    coordinatebuffer(n, ::Val{true}) = Base.StringVector(n)
end
coordtext(c) = coordtext(c, Val(STRING_VECTOR_AVAILABLE))
@noinline function coordtext(c, mode::Val)
    buf = coordinatebuffer(coordcapacity(c), mode)
    pos = writecoordinates!(buf, 1, c)
    resize!(buf, pos - 1)
    String(buf)
end
function writecoordinates!(buf, pos, c::Union{Tuple,Vector})
    coordinatecapacity!(buf, pos, 1)
    @inbounds buf[pos] = UInt8('[')
    pos += 1
    for (i, x) in enumerate(c)
        if i > 1
            coordinatecapacity!(buf, pos, 1)
            @inbounds buf[pos] = UInt8(',')
            pos += 1
        end
        pos = writecoordinates!(buf, pos, x)
    end
    coordinatecapacity!(buf, pos, 1)
    @inbounds buf[pos] = UInt8(']')
    pos + 1
end
@inline function writecoordinates!(buf, pos, x::Union{Float32,Float64})
    isfinite(x) || throw(ArgumentError("$(Float64(x)) not allowed to be written in JSON spec; pass `allownan=true` to allow anyway"))
    # 32 covers shortest Float32/Float64 output and Ryu's scratch space.
    coordinatecapacity!(buf, pos, 32)
    Base.Ryu.writeshortest(buf, pos, x)
end

# Testable public-API fallback, also used for non-native coordinate types and
# A's exceptional NaN/Inf retry. No mutable global switch in the read hot path.
struct PublicCoordinateStyle <: StructUtils.StructStyle end
struct CoordinateFallback <: Exception end
readcoordinates(st, ::Type{C}, src) where {C} = readcoordinates_public(st, C, src)
coordinatetype(::Type{T}) where {T<:Number} = T
coordinatetype(::Type{C}) where {C<:Tuple} = eltype(C)
coordinatetype(::Type{Vector{C}}) where {C} = coordinatetype(C)

# JSON's byte-span accessors are internal. Keep all use within this guard and
# fall back to StructUtils.applyeach if JSON changes the interface. Check the
# options layout too: bypassing JSON's array reader must retain its depth limit.
const COORDINATE_SCANNER_AVAILABLE = all(n -> isdefined(JSON, n),
    (:LazyValue, :getbuf, :getpos, :getdepth, :getopts, :LazyOptions)) &&
    hasfield(JSON.LazyOptions, :maxdepth)
@static if COORDINATE_SCANNER_AVAILABLE
    @noinline function readcoordinates(st, ::Type{C}, src::JSON.LazyValue) where {C}
        if coordinatetype(C) <: Union{Float32,Float64} &&
                !(StructUtils.parentstyle(st) isa PublicCoordinateStyle) && !nonfinitestyle(st)
            buf = JSON.getbuf(src)
            bytes = buf isa AbstractString ? codeunits(buf) : buf
            try
                return scancoordinates(C, bytes, JSON.getpos(src), length(bytes),
                    Int(JSON.getdepth(src)), Int(JSON.getopts(src).maxdepth))
            catch e
                # Let A report malformed input, including counting/skipping
                # extra non-numeric components before its dimension retry.
                e isa Union{ArgumentError,CoordinateFallback} || rethrow()
            end
        end
        readcoordinates_public(st, C, src)
    end
end

@noinline badcoordinates() = throw(ArgumentError("invalid JSON coordinates"))
@inline digit(b::UInt8) = UInt8('0') <= b <= UInt8('9')
@inline scanbyte(bytes, pos, len) = pos <= len ? @inbounds(bytes[pos]) : 0x00
@inline function coordinatews(bytes, pos, len)
    while scanbyte(bytes, pos, len) in (0x20, 0x09, 0x0a, 0x0d)
        pos += 1
    end
    pos
end
@inline function arraystart(bytes, pos, len, depth, maxdepth)
    depth < maxdepth || throw(ArgumentError("JSON coordinates exceed maximum depth $maxdepth"))
    scanbyte(bytes, pos, len) == UInt8('[') || badcoordinates()
    coordinatews(bytes, pos + 1, len)
end
function scancoordinates(::Type{Vector{C}}, bytes, pos, len, depth, maxdepth) where {C}
    pos = arraystart(bytes, pos, len, depth, maxdepth)
    out = C[]
    scanbyte(bytes, pos, len) == UInt8(']') && return out, pos + 1
    while true
        x, pos = scancoordinates(C, bytes, pos, len, depth + 1, maxdepth)
        push!(out, x)
        pos = coordinatews(bytes, pos, len)
        b = scanbyte(bytes, pos, len)
        b == UInt8(']') && return out, pos + 1
        b == UInt8(',') || badcoordinates()
        pos = coordinatews(bytes, pos + 1, len)
    end
end
function scanposition(::Type{C}, bytes, pos, len, depth, maxdepth) where {C<:Tuple}
    pos = arraystart(bytes, pos, len, depth, maxdepth)
    D = fieldcount(C)
    values = ntuple(_ -> zero(eltype(C)), Val(fieldcount(C)))
    n = 0
    if scanbyte(bytes, pos, len) != UInt8(']')
        while true
            x, pos = scancoordinates(eltype(C), bytes, pos, len, depth + 1, maxdepth)
            n += 1
            n <= D && (values = Base.setindex(values, x, n))
            pos = coordinatews(bytes, pos, len)
            b = scanbyte(bytes, pos, len)
            b == UInt8(']') && break
            b == UInt8(',') || badcoordinates()
            pos = coordinatews(bytes, pos + 1, len)
        end
    end
    n > D && throw(DimensionError(n, D))
    n == D || throw(dimensionerror(n, D))
    values, pos + 1
end

# Emit common arities directly into tuple slots, avoiding runtime tuple
# updates/counts. Other arities retain the general scanner; excess components
# use A's exact counting/retry.
@generated function scancoordinates(::Type{C}, bytes, pos, len, depth, maxdepth) where {C<:Tuple}
    D = fieldcount(C)
    D in (2, 3) || return :(scanposition(C, bytes, pos, len, depth, maxdepth))
    components = [gensym(:component) for _ in 1:D]
    # Keep the position reader inside the loop over positions.
    steps = Any[Expr(:meta, :inline), :(pos = arraystart(bytes, pos, len, depth, maxdepth))]
    for i in 1:D
        push!(steps, quote
            $(components[i]), pos = scancoordinates(eltype(C), bytes, pos, len, depth + 1, maxdepth)
            pos = coordinatews(bytes, pos, len)
            b = scanbyte(bytes, pos, len)
        end)
        if i < D
            push!(steps, quote
                b == UInt8(']') && throw(dimensionerror($i, $D))
                b == UInt8(',') || badcoordinates()
                pos = coordinatews(bytes, pos + 1, len)
            end)
        end
    end
    push!(steps, :(b == UInt8(']') || throw(CoordinateFallback())))
    push!(steps, :(return ($(Expr(:tuple, components...)), pos + 1)))
    Expr(:block, steps...)
end

# Strict JSON number grammar, independently of Parsers' more permissive syntax.
# Digits are accumulated while the grammar is checked. A token without exponent,
# at most 18 bytes long and whose digits form an integer of at most 2^53, is one
# division of two exact Float64 values away from its correctly rounded Float64:
# Parsers is not called. This is the exact case of Clinger, "How to Read
# Floating Point Numbers Accurately" (1990), section 7. -73.987654 has the
# digits 73987654 and 6 decimals: it is read as -(73987654.0 / 1e6). The 18
# bytes limit the digits to 18, which fit in 64 bits, and the decimals to 16,
# the last power of ten in the table below.
# A Float32 is that Float64 rounded again, unless that Float64 lies exactly
# halfway between two Float32 values: the Float64 alone does not then tell which
# of the two is nearest. The Float64 of 8.000000476837159 is halfway between
# 8.0f0 and 8.000001f0 and would round to 8.0f0, but the decimal lies above that
# halfway point, nearer to 8.000001f0.
# A token without exponent that the division does not convert, of at most 19
# digits that are not all zero, still has its digits exact in 64 bits: Parsers'
# Eisel-Lemire kernel rounds them to T without a second scan of the text. This
# is how 8.000000476837159 is read as a Float32, and 99.92146921713491 (digits
# above 2^53) in both types. The kernel returns the bit pattern of the result,
# or a negative code. A token that gets a negative code, like every other token
# the division does not convert, goes to Parsers, which converts its text to T:
# 1.5e3 (an exponent), 99999999999999999999 (20 digits). (Parsers before 2.8.11
# has no such kernel, and does not always round correctly.)
# The kernel is internal to Parsers. The probes below run when this package is
# precompiled: a kernel that is absent, or that no longer returns these bit
# patterns, is not used, and Parsers converts these tokens from their text.
function floatkernelworks(kernel)
    try
        # Float64: 19 digits, 18 decimals (the scanner sends no more), more than
        # 2^63, and two exact ties.
        kernel(Float64, UInt64(7398765432109876123), -17) === reinterpret(Int64, 73.98765432109876123) &&
            kernel(Float64, UInt64(1234567890123456789), -18) === reinterpret(Int64, 1.234567890123456789) &&
            kernel(Float64, UInt64(9999999999999999999), 0) === reinterpret(Int64, 1.0e19) &&
            kernel(Float64, UInt64(9007199254740993), 0) === reinterpret(Int64, 9007199254740992.0) &&
            kernel(Float64, UInt64(45035996273704975), -1) === reinterpret(Int64, 4503599627370498.0) &&
            # Float32: 19 digits, an exact tie, and 8.000000476837159, which a
            # detour through Float64 would round to 8.0.
            kernel(Float32, UInt64(7398765432109876123), -17) === Int64(reinterpret(UInt32, 73.98765432109876123f0)) &&
            kernel(Float32, UInt64(16777217), 0) === Int64(reinterpret(UInt32, 16777216f0)) &&
            kernel(Float32, UInt64(8000000476837159), -15) === Int64(0x41000001)
    catch
        false
    end
end
const FLOAT_KERNEL_AVAILABLE = isdefined(Parsers, :_eisel_lemire) && floatkernelworks(Parsers._eisel_lemire)
@inline floatfrombits(::Type{Float64}, bits::Int64) = reinterpret(Float64, bits % UInt64)
@inline floatfrombits(::Type{Float32}, bits::Int64) = reinterpret(Float32, bits % UInt32)
const EXACT_POWERS_OF_TEN = (1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11,
    1e12, 1e13, 1e14, 1e15, 1e16) # a token of 18 bytes has at most 16 decimals
@inline function scancoordinates(::Type{T}, bytes, pos, len, depth, maxdepth) where {T<:Union{Float32,Float64}}
    first = pos
    b = scanbyte(bytes, pos, len)
    negative = b == UInt8('-')
    if negative
        pos += 1
        b = scanbyte(bytes, pos, len)
    end
    mantissa = zero(UInt64)
    if b == UInt8('0')
        pos += 1
        b = scanbyte(bytes, pos, len)
        digit(b) && badcoordinates()
    else
        UInt8('1') <= b <= UInt8('9') || badcoordinates()
        while true
            mantissa = 10mantissa + (b - UInt8('0'))
            pos += 1
            b = scanbyte(bytes, pos, len)
            digit(b) || break
        end
    end
    decimals = 0
    point = b == UInt8('.')
    if point
        pos += 1
        b = scanbyte(bytes, pos, len)
        digit(b) || badcoordinates()
        start = pos
        while true
            mantissa = 10mantissa + (b - UInt8('0'))
            pos += 1
            b = scanbyte(bytes, pos, len)
            digit(b) || break
        end
        decimals = pos - start
    end
    if b == UInt8('e') || b == UInt8('E')
        pos += 1
        b = scanbyte(bytes, pos, len)
        if b == UInt8('+') || b == UInt8('-')
            pos += 1
            b = scanbyte(bytes, pos, len)
        end
        digit(b) || badcoordinates()
        while digit(b)
            pos += 1
            b = scanbyte(bytes, pos, len)
        end
        return coordinatefloat(T, bytes, first, pos - 1), pos
    end
    if pos - first <= 18 && mantissa <= 0x0020000000000000
        value = @inbounds Float64(mantissa) / EXACT_POWERS_OF_TEN[decimals + 1]
        # A treats the integer token -0 as Int64(0); decimal zeros retain their
        # sign. Keep that distinction byte-for-byte on re-serialization.
        signed = negative & ((mantissa != 0) | point)
        T === Float64 && return (signed ? -value : value), pos
        if (reinterpret(UInt64, value) & 0x000000001fffffff) != 0x0000000010000000
            narrow = Float32(value)
            return (signed ? -narrow : narrow), pos
        end
    end
    @static if FLOAT_KERNEL_AVAILABLE
        if pos - first - negative - point <= 19 && mantissa != 0
            bits = Parsers._eisel_lemire(T, mantissa, -decimals)
            bits >= 0 && return (negative ? -floatfrombits(T, bits) : floatfrombits(T, bits)), pos
        end
    end
    coordinatefloat(T, bytes, first, pos - 1), pos
end
# Parsers' reader is large: kept out of line, it is not copied into every loop
# over positions.
@static if pkgversion(Parsers) < v"3"
    @noinline function coordinatefloat(::Type{T}, bytes, first, last) where {T}
        result = Parsers.xparse2(T, bytes, first, last)
        Parsers.invalid(result.code) && badcoordinates()
        result.val
    end
else
    @noinline coordinatefloat(::Type{T}, bytes, first, last) where {T} =
        Parsers.parsefloat(T, bytes, first, last)[1]
end
