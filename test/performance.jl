using Random

# Exercise the same make methods with the scanner disabled, using only the
# public JSON.parse/StructUtils APIs. This also covers a future failed guard.
publicread(s, T=Float64, D=2; kw...) = publicread(s, GeoJSON.Point{D,T}; kw...)
publicread(s, ::Type{G}; kw...) where {G<:GeoJSON.GeoJSONT} = JSON.parse(s, G;
    dicttype=Dict{String,Any}, style=GeoJSON.PublicCoordinateStyle(), kw...)

# A byte vector that counts its reads, to check that the scanner reads a token once.
struct CountedBytes <: AbstractVector{UInt8}
    bytes::Vector{UInt8}
    reads::Base.RefValue{Int}
end
CountedBytes(text::AbstractString) = CountedBytes(Vector{UInt8}(text), Ref(0))
Base.size(c::CountedBytes) = size(c.bytes)
Base.@propagate_inbounds Base.getindex(c::CountedBytes, i::Int) = (c.reads[] += 1; c.bytes[i])

@testset "Coordinate fast paths and fallback" begin
    rng = MersenneTwister(34)
    # Random positions need one representative geometry, not the full
    # dimension/type/depth product. The literals below cover both float types,
    # every nesting depth, malformed numbers and the public fallback.
    G = GeoJSON.LineString{2,Float64}
    for n in (0, 3, 15)
        coords = [(randn(rng) * 180, randn(rng) * 180) for _ in 1:n]
        text = JSON.json((type="LineString", coordinates=coords))
        fast = JSON.parse(text, G)
        slow = publicread(text, G)
        @test isequal(GeoJSON.coordinates(fast), GeoJSON.coordinates(slow))
        @test GeoJSON.write(fast) == JSON.json(slow; sort_keys=false)
        @test GeoJSON.write(JSON.parse(GeoJSON.write(fast), G)) == GeoJSON.write(fast)
    end
    for T in (Float32, Float64), token in ("-0", "-0.0", "0e0", "1E+2", "1e-400", "1e400",
        "1.000000059604644775390625000001", "123456789012345678901234567890", "-1.7976931348623157e308")
        s = """{"type":"Point","coordinates":[ \n$token,\t0 ],"bbox":[$token,0,1,1]}"""
        a = JSON.parse(s, GeoJSON.Point{2,T}); b = publicread(s, T)
        @test isequal(a.coordinates, b.coordinates)
        bytes = codeunits("[$token,0]")
        @test isequal(GeoJSON.scancoordinates(NTuple{2,T}, bytes, 1, length(bytes), 0, 512)[1], b.coordinates)
        @test isequal(GeoJSON.bbox(a), GeoJSON.bbox(b))
    end
    # One token per conversion path of the scanner: the division, each power of
    # ten of its table and one decimal more, digits past 2^53, 20 digits or more,
    # an exponent. The expected value is the decimal rounded once to T.
    exact = ["1.5", "-73.987654", "0.1", "16777217", "99.92146921713491", "17.362962158255345",
        "1.2345678901234567", "-73.98765432109876123", "4.000000000000000444", "9007199254740993",
        "99999999999999999999", "18446744073709551617", "0.12345678901234567891",
        "-0.000000000000000000", "1.5e3", "-2.5E-3", "1e22", "1e-5", "-1.7976931348623157e308"]
    # With 17 decimals the token has 19 bytes: the division, whose table stops at
    # 10^16, must not take it.
    append!(exact, [d == 0 ? "3" : "0." * "0"^(d - 1) * "3" for d in 0:17])
    # Parsers before 2.8.11 does not round these correctly: three Float32 values
    # next to a halfway point, and a Float64 tie with a decimal.
    pkgversion(GeoJSON.Parsers) >= v"2.8.11" && append!(exact,
        ["8.000000476837159", "8.000001430511474", "-8.000000476837159", "4503599627370497.5"])
    for T in (Float32, Float64), token in exact
        expected = setprecision(() -> T(parse(BigFloat, token)), BigFloat, 512)
        s = """{"type":"Point","coordinates":[$token,0]}"""
        @test JSON.parse(s, GeoJSON.Point{2,T}).coordinates[1] === expected
        @test publicread(s, T).coordinates[1] === expected
    end
    # The scanner reads each byte of a short token once, plus the byte that ends it.
    for T in (Float32, Float64), token in ("1.5", "-73.987654", "179.999999", "0.0000000000000003")
        counted = CountedBytes(token * ",")
        GeoJSON.scancoordinates(T, counted, 1, length(counted), 0, 512)
        @test counted.reads[] == ncodeunits(token) + 1
    end
    # The table of that division holds 10^0 to 10^16, each one exact in Float64.
    @test length(GeoJSON.EXACT_POWERS_OF_TEN) == 17
    @test all(d -> GeoJSON.EXACT_POWERS_OF_TEN[d + 1] == big(10)^d, 0:16)
    # With Parsers' kernel, so does it for a token of at most 19 digits.
    if GeoJSON.FLOAT_KERNEL_AVAILABLE
        for T in (Float32, Float64), token in ("99.92146921713491", "-73.98765432109876123",
                "9007199254740993", "16777217", "4503599627370497.5", "1.234567890123456789")
            counted = CountedBytes(token * ",")
            GeoJSON.scancoordinates(T, counted, 1, length(counted), 0, 512)
            @test counted.reads[] == ncodeunits(token) + 1
        end
    end
    # Parsers has this kernel from 2.8.11 on. This fails when a later Parsers drops
    # or changes it: long coordinates would otherwise go back to two passes unseen.
    @test GeoJSON.FLOAT_KERNEL_AVAILABLE == (pkgversion(GeoJSON.Parsers) >= v"2.8.11")
    # The guard refuses these altered kernels.
    if GeoJSON.FLOAT_KERNEL_AVAILABLE
        kernel = GeoJSON.Parsers._eisel_lemire
        @test !GeoJSON.floatkernelworks((T, m, q) -> kernel(T, m, q) + 1)
        @test !GeoJSON.floatkernelworks((T, m, q) -> kernel(Float64, m, q))
        @test !GeoJSON.floatkernelworks((T, m, q) -> reinterpret(Float64, kernel(Float64, m, q)))
        @test !GeoJSON.floatkernelworks((T, m, q) -> error("changed"))
        # a kernel that rounds a Float32 through Float64
        @test !GeoJSON.floatkernelworks((T, m, q) -> T === Float32 ?
            Int64(reinterpret(UInt32, Float32(reinterpret(Float64, kernel(Float64, m, q))))) : kernel(T, m, q))
        # a kernel that is wrong on one probe only
        for (S, mantissa, exponent) in ((Float64, 7398765432109876123, -17),
                (Float64, 1234567890123456789, -18), (Float64, 9999999999999999999, 0),
                (Float64, 9007199254740993, 0), (Float64, 45035996273704975, -1),
                (Float32, 7398765432109876123, -17), (Float32, 16777217, 0),
                (Float32, 8000000476837159, -15))
            @test !GeoJSON.floatkernelworks((T, m, q) ->
                kernel(T, m, q) + ((T, m, q) == (S, mantissa, exponent)))
        end
    end
    for bad in ("01", "1.", ".5", "+1", "1e", "1e+", "--1", "true", "null", "\"1\"", "NaN", "Inf", "-NaN")
        s = """{"type":"Point","coordinates":[$bad,0]}"""
        @test_throws ArgumentError JSON.parse(s, GeoJSON.Point{2,Float64})
        @test_throws ArgumentError publicread(s)
    end
    for bad in ("[1,]", "[1 2]", "[,1]", "[1,2", "[1,2,,3]", "[1,2]x")
        s = """{"type":"Point","coordinates":$bad}"""
        @test_throws ArgumentError JSON.parse(s, GeoJSON.Point{2,Float64})
        @test_throws ArgumentError publicread(s)
    end
    if GeoJSON.COORDINATE_SCANNER_AVAILABLE
    for (kind, coords, depth) in (("Point", "[1,2]", 2), ("LineString", "[[1,2]]", 3),
            ("Polygon", "[[[1,2]]]", 4), ("MultiPolygon", "[[[[1,2]]]]", 5))
        s = """{"type":"$kind","coordinates":$coords}"""
        G = getfield(GeoJSON, Symbol(kind)){2,Float64}
        for maxdepth in (depth-1, depth)
            if maxdepth < depth
                @test_throws ArgumentError JSON.parse(s, G; maxdepth)
                @test_throws ArgumentError publicread(s, G; maxdepth)
            else
                @test GeoJSON.coordinates(JSON.parse(s, G; maxdepth)) == GeoJSON.coordinates(publicread(s, G; maxdepth))
            end
        end
    end
    end
    diagnostic(f) = try f(); nothing catch e; (typeof(e), sprint(showerror, e)) end
    for T in (Float32, Float64), value in (T(NaN), T(Inf), T(-Inf))
        expected = diagnostic(() -> JSON.json(value))
        @test first(expected) === ArgumentError
        for g in (GeoJSON.Point(coordinates=(value, T(0))),
                  GeoJSON.Polygon(coordinates=[[(T(0), value)]]),
                  GeoJSON.Point{2,T}(T[value, 0, 1, 1], (T(0), T(0))),
                  GeoJSON.Feature{2,T}(properties=Dict{Symbol,Any}(:value => value)))
            @test diagnostic(() -> GeoJSON.write(g)) == expected
        end
    end
    for T in (Float32, Float64)
        values = T[0, -0.0, 1, -1, floatmin(T), nextfloat(T(0)), floatmax(T), 1e-5, 1e6]
        points = [(x, y) for x in values for y in values]
        U = T === Float32 ? UInt32 : UInt64
        for _ in 1:1000
            x = reinterpret(T, rand(rng, U))
            isfinite(x) && push!(points, (x, zero(T)))
        end
        @test GeoJSON.coordtext(points, Val(false)) == JSON.json(points)
        if GeoJSON.STRING_VECTOR_AVAILABLE
            @test GeoJSON.coordtext(points, Val(true)) == GeoJSON.coordtext(points, Val(false))
        end
        g = GeoJSON.LineString(coordinates=points)
        @test GeoJSON.write(g) == JSON.json(g; sort_keys=false)
    end
    for T in (Float32, Float64)
        for g in (GeoJSON.Point{0,T}(nothing, ()), GeoJSON.LineString{0,T}(nothing, [(), ()]))
            @test GeoJSON.write(g) == JSON.json(g; sort_keys=false)
        end
    end
    warning = "Failed to parse GeoJSON as 2D, trying 3D. Set `ndim` to 3 to avoid this warning."
    @test_logs (:warn, warning) @test_throws ArgumentError GeoJSON.read(
        """{"type":"Point","coordinates":[1,2,true]}""")
    # One non-native scalar type exercises the shared public fallback without
    # compiling every geometry and writer for several uncommon number types.
    s = """{"type":"LineString","coordinates":[[1,2],[3,4]]}"""
    G = GeoJSON.LineString{2,Int}
    g = JSON.parse(s, G)
    @test g.coordinates == publicread(s, G).coordinates
    @test GeoJSON.write(g) == JSON.json(g; sort_keys=false)
end

# Retain A's exact schema algorithm as a differential oracle, including its
# unusual field-named properties and Set/Dict ordering.
function schema_A(features)
    # Otherwise find the shared names
    names = Set{Symbol}()
    types = Dict{Symbol,Type}()
    for feature in features
        props = GeoJSON.properties(feature)
        isnothing(props) && continue
        if isempty(names)
            for k in keys(props)
                k === :geometry && continue
                push!(names, k)
                types[k] = GeoJSON.missT(typeof(props[k]))
            end
            push!(names, :geometry)
            types[:geometry] = GeoJSON.missT(typeof(GeoJSON.geometry(feature)))
        else
            for nm in names
                T = types[nm]
                if haskey(props, nm)
                    v = props[nm]
                    if !(GeoJSON.missT(typeof(v)) <: T)
                        types[nm] = Union{T,GeoJSON.missT(typeof(v))}
                    end
                elseif hasfield(typeof(feature), nm)
                    v = getfield(feature, nm)
                    if !(GeoJSON.missT(typeof(v)) <: T)
                        types[nm] = Union{T,GeoJSON.missT(typeof(v))}
                    end
                elseif !(T isa Union && T.a === Missing)
                    types[nm] = Union{Missing,types[nm]}
                end
            end
            for (k, v) in pairs(props)
                k === :geometry && continue
                if !(k in names)
                    push!(names, k)
                    types[k] = Union{Missing,GeoJSON.missT(typeof(v))}
                end
            end
        end
    end
    return collect(names), types
end
@testset "Eager schema matches A" begin
    rng = MersenneTwister(145)
    for _ in 1:80
        features = GeoJSON.Feature{2,Float32}[]
        for i in 1:rand(rng, 0:20)
            props = Dict{Symbol,Any}()
            for k in (:a, :b, :c, :id, :bbox, :properties, :geometry)
                rand(rng, Bool) || continue
                props[k] = rand(rng, (nothing, missing, 1, 1.0, true, "text", [1,2], Int, Vector, Union{Missing,Int}))
            end
            g = rand(rng, Bool) ? nothing : GeoJSON.Point(coordinates=(1f0,2f0))
            push!(features, GeoJSON.Feature{2,Float32}(i, nothing, g, props))
        end
        names, types = schema_A(features)
        actual_names, actual_types = GeoJSON.property_schema(features)
        @test actual_names == names
        @test collect(actual_types) == collect(types)
        fc = GeoJSON.FeatureCollection(features=features)
        @test getfield(fc, :names) == names && getfield(fc, :types) == types
    end
end

coordinate_read_allocations(s, style) = @allocated JSON.parse(s, GeoJSON.GeoJSONT{2,Float64}; style)
@testset "Coordinate read allocations" begin
    s = JSON.json((type="LineString", coordinates=[(Float64(i), Float64(-i)) for i in 1:5000]))
    fast = GeoJSON.StructUtils.DefaultStyle()
    slow = GeoJSON.PublicCoordinateStyle()
    coordinate_read_allocations(s, fast); coordinate_read_allocations(s, slow)
    # Removing the per-position sinks should save at least 100 kB here. Use a
    # relative, warmed measurement so this survives Julia allocator changes.
    if GeoJSON.COORDINATE_SCANNER_AVAILABLE
        @test coordinate_read_allocations(s, fast) + 100_000 < coordinate_read_allocations(s, slow)
    end
    bytes = codeunits("[[1.5,2.5],[3.5,4.5]]")
    @test (@inferred GeoJSON.scancoordinates(Vector{NTuple{2,Float64}}, bytes, 1, length(bytes), 0, 512))[1] == [(1.5,2.5),(3.5,4.5)]
end


schema_allocations(features) = @allocated GeoJSON.property_schema(features)
@testset "Eager schema allocations" begin
    p = GeoJSON.Point(coordinates=(1f0,2f0))
    features = [GeoJSON.Feature(geometry=p, properties=Dict{Symbol,Any}(:a=>1, :b=>"text")) for _ in 1:4000]
    schema_allocations(features); schema_allocations(features)
    # Per-property type callbacks/iterator boxes add megabytes on this input.
    # The eager pass should allocate mainly its small per-column state.
    @test schema_allocations(features) < 200_000
end


@testset "Guarded outer buffer hint and public fallback" begin
    for T in (Float32, Float64)
        g = GeoJSON.LineString(coordinates=[(T(1.25), T(-2.5)), (T(3.125), T(4.75))])
        f = GeoJSON.Feature(geometry=g, properties=Dict{Symbol,Any}(:object=>"value", :capacity=>7))
        fc = GeoJSON.FeatureCollection(features=fill(f, 300))
        @test GeoJSON.write(fc) == GeoJSON.writejson(fc, Val(false)) == JSON.json(fc; sort_keys=false)
    end
end


@testset "Strided byte input ownership" begin
    source = """{"type":"FeatureCollection","features":[{"type":"Feature","geometry":{"type":"Point","coordinates":[1.25,2.5]},"properties":{"s":"owned"}}]}"""
    parent = zeros(UInt8, 2 * sizeof(source))
    parent[1:2:end] = codeunits(source)
    before = copy(parent)
    bytes = view(parent, 1:2:length(parent))
    expected = collect(GeoJSON.read(source))
    eager = collect(GeoJSON.read(bytes))
    lazy = GeoJSON.read(bytes; lazyfc=true)
    @test eager == collect(lazy) == expected
    @test parent == before
    fill!(parent, 0x20)
    @test eager == collect(lazy) == expected
end


@testset "Bounded input normalization" begin
    source = """{"type":"Point","coordinates":[1.25,2.5]}"""
    text = "not JSON: " * source * " trailing garbage"
    fragment = SubString(text, 11, 10 + sizeof(source))
    @test GeoJSON.read(fragment) == GeoJSON.read(source)
    parent = Vector{UInt8}(text)
    fragment = view(parent, 11:10+sizeof(source))
    @test GeoJSON.read(fragment) == GeoJSON.read(source)
    @test (@inferred codeunit(GeoJSON.inputtext(fragment), 1)) == UInt8('{')
    @test GeoJSON.read(codeunits(source)).coordinates == (1.25f0,2.5f0)
    for invalid in (source * " x", "{\"type\":\"Point\"} x", source[1:end-1])
        diagnostic(f) = try f(); nothing catch e; (typeof(e), sprint(showerror, e)) end
        expected = diagnostic(() -> JSON.parse(invalid, GeoJSON.GeoJSONT{2,Float32}; dicttype=Dict{String,Any}))
        text = "prefix" * invalid * "suffix"
        for input in (invalid, SubString(text, 7, 6 + sizeof(invalid)), view(Vector{UInt8}(text), 7:6+sizeof(invalid)))
            @test diagnostic(() -> GeoJSON.read(input)) == expected
            @test sizeof(GeoJSON.inputtext(input)) == sizeof(invalid)
        end
    end
end

function owned_input_text(source)
    prefix = "é🙂"
    text = prefix * source * " trailing garbage"
    start = ncodeunits(prefix) + 1
    GeoJSON.inputtext(SubString(text, start, start + ncodeunits(source) - 1))
end
@testset "Normalized input owns its backing store" begin
    source = """{"type":"Point","coordinates":[1.25,2.5]}"""
    text = owned_input_text(source)
    GC.gc()
    @test GeoJSON._parse(text, GeoJSON.GeoJSONT{2,Float32}).coordinates == (1.25f0,2.5f0)
    GC.gc()
    @test text == source
    @test GeoJSON.inputtext(source) === source
    for bytes in (Vector{UInt8}(source), view(Vector{UInt8}(source), 1:sizeof(source)))
        normalized = GeoJSON.inputtext(bytes)
        fill!(bytes, UInt8(' '))
        @test normalized == source
    end
    @test GeoJSON.inputtext(UInt8[]) == ""
    @test GeoJSON.inputtext(view(UInt8[], 1:0)) == ""
end

@testset "General coordinate arities and writer values" begin
    # Arity 2/3 has generated code; other arities use the general scanner.
    # Compare both implementations through the typed JSON API, including its
    # exact dimension errors, rather than testing scanner internals alone.
    for T in (Float32, Float64), D in (1, 4)
        G = GeoJSON.Point{D,T}
        values = collect(1:D)
        text = JSON.json((type="Point", coordinates=values))
        fast = JSON.parse(text, G)
        @test fast.coordinates === Tuple(T.(values))
        @test fast.coordinates === publicread(text, G).coordinates
        @test JSON.parse(GeoJSON.write(fast), G).coordinates === fast.coordinates
        for coordinates in (Int[], values[1:end-1])
            short = JSON.json((type="Point", coordinates))
            @test_throws ArgumentError JSON.parse(short, G)
            @test_throws ArgumentError publicread(short, G)
        end
        long = JSON.json((type="Point", coordinates=[values; D+1]))
        @test_throws GeoJSON.DimensionError JSON.parse(long, G)
        @test_throws GeoJSON.DimensionError publicread(long, G)
        for bad in ("[1 2]", "[1,]", "[1,2", "[true,2,3,4]")
            @test_throws ArgumentError JSON.parse("""{"type":"Point","coordinates":$bad}""", G)
        end
    end
    p = GeoJSON.Point(coordinates=(1.0, 2.0))
    for id in (1.25, big(typemax(Int64)) + 1, "float-id")
        feature = GeoJSON.Feature(; id, geometry=p, properties=Dict{Symbol,Any}())
        @test JSON.parse(GeoJSON.write(feature))["id"] == id
    end
    # The exceptional nonfinite reader also carries optional collection CRS.
    for crs in (nothing, Dict("type" => "name", "properties" => Dict("name" => "EPSG:4326")))
        text = JSON.json((type="FeatureCollection", crs, features=[
            (type="Feature", geometry=(type="Point", coordinates=[NaN, 2.0]), properties=nothing)]); allownan=true)
        fc = GeoJSON.read(text)
        @test isnan(first(fc).geometry.coordinates[1])
        @test (getfield(fc, :crs) === nothing) == (crs === nothing)
    end
end
