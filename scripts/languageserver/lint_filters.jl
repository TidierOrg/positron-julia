# ---------------------------------------------------------------------------------------------
# Copyright (C) 2024-2025 Posit Software, PBC. All rights reserved.
# Licensed under the Elastic License 2.0. See LICENSE.txt for license information.
# ---------------------------------------------------------------------------------------------

# Filters StaticLint "Missing reference" hints for identifiers that are
# arguments to macros which may not evaluate them as ordinary code.
#
# Many packages ship macros that give their arguments a different meaning: in
# TidierData's `@mutate(l = str_to_int(l))` or DataFramesMeta's
# `@transform(df, :y = :x)` the bare names are column names, not variables.
# StaticLint lints macro arguments as if they were ordinary code, so every
# column name shows up as an unresolved reference.
#
# Macros from Base, Core and the standard library evaluate their arguments
# normally (`@time f(x)`, `@show x`, `@test x == 1`, ...), so missing references
# inside them are still reported. Inside any other macro call - from a package,
# defined in the workspace, or not resolvable at all - they are dropped. Other
# lint hints and parse errors are never filtered, and a missing reference that is
# the macro's own name is still reported.
#
# This is installed by redefining the 3-argument `collect_hints(cst, env,
# missingrefs)` method, which is the entry point LanguageServer.jl calls when
# publishing diagnostics. The recursive walk uses the 6-argument method and is
# left untouched. Redefining a method at runtime does not invalidate
# StaticLint's precompile cache.

module PositronLintFilters

import ..LanguageServer
const StaticLint = LanguageServer.StaticLint
const CSTParser = LanguageServer.CSTParser
const SymbolServer = StaticLint.SymbolServer
using .CSTParser: EXPR

# Root module names whose macros evaluate their arguments as ordinary code.
function is_transparent_root(root::Symbol)
    root === :Base || root === :Core || haskey(SymbolServer.stdlibs, root)
end

function root_module(ref::SymbolServer.VarRef)
    while ref.parent !== nothing
        ref = ref.parent
    end
    return ref.name
end

# The binding a macro name refers to: `@m` or `Mod.@m`.
function macro_ref(name::EXPR)
    if CSTParser.isidentifier(name)
        return StaticLint.refof(name)
    elseif CSTParser.is_getfield_w_quotenode(name)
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
    parent = CSTParser.parentof(x)
    while parent isa EXPR
        if CSTParser.ismacrocall(parent) && !isempty(parent.args) &&
           child !== parent.args[1] && !is_transparent_macro(parent.args[1])
            return true
        end
        child = parent
        parent = CSTParser.parentof(parent)
    end
    return false
end

function is_missing_ref_hint(x::EXPR)
    StaticLint.headof(x) === :errortoken && return false
    StaticLint.haserror(x) && StaticLint.errorof(x) isa StaticLint.LintCodes && return false
    return true
end

function filter_hints!(errs)
    filter!(errs) do (_, x)
        !(is_missing_ref_hint(x) && in_opaque_macro_args(x))
    end
end

function install!()
    # Only patch the signature this file was written against.
    hasmethod(StaticLint.collect_hints, Tuple{EXPR,Any,Any,Bool,Vector{Tuple{Int,EXPR}},Int}) || begin
        @warn "StaticLint.collect_hints has changed shape; macro-argument missing-reference filtering is disabled."
        return false
    end
    @eval StaticLint function collect_hints(x::EXPR, env, missingrefs)
        errs = collect_hints(x, env, missingrefs, false, Tuple{Int,EXPR}[], 0)
        return $(filter_hints!)(errs)
    end
    return true
end

end # module PositronLintFilters
