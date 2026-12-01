# ---------------------------------------------------------------------------------------------
# Copyright (C) 2024-2025 Posit Software, PBC. All rights reserved.
# Licensed under the Elastic License 2.0. See LICENSE.txt for license information.
# ---------------------------------------------------------------------------------------------

# Refines StaticLint "Missing reference" diagnostics for identifiers inside the
# arguments of macros that may not evaluate them as ordinary code.
#
# Many packages ship macros that give their arguments a different meaning: in
# TidierData's `@mutate(l = str_to_int(l))` the bare `l`s are column names, not
# variables. StaticLint lints macro arguments as if they were ordinary code, so
# every column name shows up as an unresolved reference.
#
# Macros from Base, Core and the standard library evaluate their arguments
# normally (`@time f(x)`, `@show x`, `@test x == 1`, ...), so nothing inside
# them changes. Inside any other macro call - from a package, defined in the
# workspace, or not resolvable at all - a missing reference is:
#
# - kept as is when it's in call position (`str_to_inr(l)`, `g.(l)`): even in
#   data macros, functions are evaluated normally, so a typo there is real;
# - dropped when the file names it as a column somewhere: a keyword argument
#   (`DataFrame(l = ...)`), the target of an assignment (`@mutate(part = ...)`,
#   `@rename(new = old)`), a symbol (`:l`, `df.l`) or a string (`"l"`);
# - otherwise turned into an Information diagnostic with the code
#   `COLUMN_CODE`. The extension drops these when the name is a column of a
#   table in the running Julia session (src/macro-column-diagnostics.ts), so a
#   column read from a file stops being flagged once the code loading it has
#   run, while a typo still is.
#
# Other lint hints and parse errors are never changed, and a missing reference
# that is the macro's own name is still reported.
#
# Mechanics: `collect_hints(cst, env, missingrefs)` - the 3-argument entry
# point LanguageServer.jl's `mark_errors` calls - is redefined to classify the
# hints, drop the ones above and record which of the rest should be retagged.
# A more specific `mark_errors(::Document, ::Vector{Diagnostic})` method
# `invoke`s the original and then rewrites the recorded diagnostics. The
# recursive walk uses the 6-argument `collect_hints` method and is untouched.
# Redefining methods at runtime doesn't invalidate any precompile cache.

module PositronLintFilters

import ..LanguageServer
const StaticLint = LanguageServer.StaticLint
const CSTParser = LanguageServer.CSTParser
const SymbolServer = StaticLint.SymbolServer
using .CSTParser: EXPR, headof, valof, parentof

"Diagnostic code for a bare name in macro arguments that may be a column."
const COLUMN_CODE = "PossibleColumnName"
const COLUMN_MESSAGE_SUFFIX = " (not a variable, or a column named in this file or the Julia session)"
const MISSING_REF_PREFIX = "Missing reference: "

# --- Which macros evaluate their arguments as ordinary code -----------------

function is_transparent_root(root::Symbol)
    root === :Base || root === :Core || haskey(SymbolServer.stdlibs, root)
end

function root_module(ref::SymbolServer.VarRef)
    while ref.parent !== nothing
        ref = ref.parent
    end
    return ref.name
end

is_getfield(x::EXPR) = CSTParser.is_getfield_w_quotenode(x)

# The binding a macro name refers to: `@m` or `Mod.@m`.
function macro_ref(name::EXPR)
    if CSTParser.isidentifier(name)
        return StaticLint.refof(name)
    elseif is_getfield(name)
        return StaticLint.refof(name.args[2].args[1])
    end
    return nothing
end

function is_transparent_macro(name::EXPR)
    ref = macro_ref(name)
    ref isa SymbolServer.SymStore || return false
    return is_transparent_root(root_module(ref.name))
end

# True when `x` sits inside the arguments of a macro call that may give its
# arguments a non-standard meaning.
function in_opaque_macro_args(x::EXPR)
    child = x
    parent = parentof(x)
    while parent isa EXPR
        if CSTParser.ismacrocall(parent) && !isempty(parent.args) &&
           child !== parent.args[1] && !is_transparent_macro(parent.args[1])
            return true
        end
        child = parent
        parent = parentof(parent)
    end
    return false
end

# --- Call position ------------------------------------------------------------

is_dot_operator(x) = x isa EXPR && CSTParser.isoperator(x) && valof(x) == "."

# `f(...)`, `f.(...)`, and the module part of `Mod.f(...)`.
function is_call_position(x::EXPR)
    p = parentof(x)
    p isa EXPR || return false
    (p.args !== nothing && !isempty(p.args) && p.args[1] === x) || return false
    if CSTParser.iscall(p)
        return true
    elseif is_dot_operator(headof(p)) && length(p.args) == 2 && headof(p.args[2]) === :tuple
        return true # broadcast call `f.(...)`
    elseif is_getfield(p)
        return is_call_position(p)
    end
    return false
end

# --- Names the file uses as columns ------------------------------------------

const IDENTIFIER_RE = r"^[\p{L}_][\p{L}\p{N}_!]*$"

function collect_column_names!(names::Set{String}, x::EXPR)
    h = headof(x)
    if h === :kw && !isempty(x.args) && CSTParser.isidentifier(x.args[1])
        push!(names, valof(x.args[1]))
    elseif CSTParser.isassignment(x) && CSTParser.isidentifier(x.args[1])
        push!(names, valof(x.args[1]))
    elseif h === :quotenode && length(x.args) == 1 && CSTParser.isidentifier(x.args[1])
        push!(names, valof(x.args[1]))
    elseif h === :STRING && valof(x) isa String && occursin(IDENTIFIER_RE, valof(x))
        push!(names, valof(x))
    end
    if x.args !== nothing
        for a in x.args
            collect_column_names!(names, a)
        end
    end
    return names
end

function file_root(x::EXPR)
    while parentof(x) isa EXPR
        x = parentof(x)
    end
    return x
end

# --- Classification -----------------------------------------------------------

is_missing_ref_identifier(x::EXPR) =
    headof(x) !== :errortoken && CSTParser.isidentifier(x) && !StaticLint.haserror(x)

is_missing_ref_hint(x::EXPR) =
    headof(x) !== :errortoken && !(StaticLint.haserror(x) && StaticLint.errorof(x) isa StaticLint.LintCodes)

"""
    classify(x, columns) -> :keep | :drop | :column

How to report the missing reference `x`, given the names `columns` the file
uses as columns.
"""
function classify(x::EXPR, columns::Set{String})
    is_missing_ref_hint(x) || return :keep
    in_opaque_macro_args(x) || return :keep
    CSTParser.isidentifier(x) || return :drop # quoted getfield hints
    is_call_position(x) && return :keep
    valof(x) in columns && return :drop
    return :column
end

"""
    refine_hints!(errs) -> errs

Drop hints that are columns named in the file, and return, alongside, one
`(name, retag)` entry per missing-reference identifier left, in order, which
`retag_diagnostics!` uses to find the diagnostics to retag.
"""
function refine_hints!(errs)
    columns = isempty(errs) ? Set{String}() : collect_column_names!(Set{String}(), file_root(errs[1][2]))
    tags = Tuple{String,Bool}[]
    filter!(errs) do (_, x)
        kind = classify(x, columns)
        kind === :drop && return false
        is_missing_ref_identifier(x) && push!(tags, (valof(x), kind === :column))
        return true
    end
    task_local_storage(:positron_missing_ref_tags, tags)
    return errs
end

"""
    retag_diagnostics!(out, first_new)

Rewrite the "Missing reference" diagnostics `mark_errors` added to `out` from
index `first_new` on, according to the tags `refine_hints!` recorded. Leaves
everything unchanged unless the diagnostics line up with the tags exactly.
"""
function retag_diagnostics!(out, first_new)
    tags = get(task_local_storage(), :positron_missing_ref_tags, nothing)
    task_local_storage(:positron_missing_ref_tags, nothing)
    tags === nothing && return out
    idxs = [i for i in first_new:length(out) if startswith(out[i].message, MISSING_REF_PREFIX)]
    length(idxs) == length(tags) || return out
    all(out[i].message == MISSING_REF_PREFIX * name for (i, (name, _)) in zip(idxs, tags)) || return out
    for (i, (name, retag)) in zip(idxs, tags)
        retag || continue
        d = out[i]
        out[i] = LanguageServer.Diagnostic(d.range, LanguageServer.DiagnosticSeverities.Information,
            COLUMN_CODE, missing, d.source, MISSING_REF_PREFIX * name * COLUMN_MESSAGE_SUFFIX, missing, missing)
    end
    return out
end

function install!()
    # Only patch the signatures this file was written against.
    if !hasmethod(StaticLint.collect_hints, Tuple{EXPR,Any,Any,Bool,Vector{Tuple{Int,EXPR}},Int}) ||
       !hasmethod(LanguageServer.mark_errors, Tuple{Any,Any}) ||
       !isdefined(LanguageServer, :Document) || !isdefined(LanguageServer, :Diagnostic) ||
       fieldcount(LanguageServer.Diagnostic) != 8
        @warn "LanguageServer.jl/StaticLint.jl have changed shape; missing references inside macro arguments are reported unfiltered."
        return false
    end
    @eval StaticLint function collect_hints(x::EXPR, env, missingrefs)
        errs = collect_hints(x, env, missingrefs, false, Tuple{Int,EXPR}[], 0)
        return $(refine_hints!)(errs)
    end
    @eval LanguageServer function mark_errors(doc::Document, out::Vector{Diagnostic})
        first_new = length(out) + 1
        invoke(mark_errors, Tuple{Any,Any}, doc, out)
        return $(retag_diagnostics!)(out, first_new)
    end
    return true
end

end # module PositronLintFilters
