# ---------------------------------------------------------------------------------------------
# Copyright (C) 2024-2025 Posit Software, PBC. All rights reserved.
# Licensed under the Elastic License 2.0. See LICENSE.txt for license information.
# ---------------------------------------------------------------------------------------------

# Patches for SymbolServer.jl's indexer script (src/server.jl).
#
# server.jl is not part of SymbolServer's precompiled module: getstore() runs
# it as a script in a fresh subprocess every time it indexes an environment.
# Patching it therefore takes effect on the next indexing run without touching
# any precompile cache, so this is applied both at install time (install.jl)
# and on every language server start (main.jl), which also covers installs made
# by older versions of the extension.
#
# Stale transitive dependency caches
# ----------------------------------
# The indexer only checks whether each *direct* dependency of the environment
# has a cache file. When a transitive dependency changes version (e.g. a
# `Pkg.update()` moves DataFrames 1.8.1 -> 1.8.3 underneath TidierData) the
# direct dependency's cache still exists, so nothing is re-indexed, and when
# the store is loaded the new DataFrames version has no cache file. SymbolServer
# then substitutes an empty placeholder module, and every name from it -
# including ones re-exported by the direct dependency, like TidierData's
# `DataFrame` - is reported as a missing reference even though
# `using DataFrames` is right there.
#
# The patch re-indexes a direct dependency whenever any package in its
# dependency tree lacks a cache file. Loading it loads its whole tree, and
# server.jl writes a cache for every package it loaded, which fills the gaps.

const SYMBOLSERVER_INDEXER_MARKER = "positron_uncached_dep"

const SYMBOLSERVER_INDEXER_HELPER = """
# [positron-julia patch] Return the name of the first non-stdlib, non-dev'ed
# package in `uuid`'s dependency tree that has no cache file, or `nothing`.
# A direct dependency whose own cache exists is otherwise never re-indexed when
# one of its dependencies changes version.
function $(SYMBOLSERVER_INDEXER_MARKER)(ctx, uuid, storedir, seen = Set{UUID}())
    try
        m = manifest(ctx)
        for dep_uuid in values(deps(frommanifest(m, uuid)))
            dep_uuid isa UUID || (dep_uuid = UUID(dep_uuid))
            dep_uuid in seen && continue
            push!(seen, dep_uuid)
            isinmanifest(ctx, dep_uuid) || continue
            is_stdlib(dep_uuid) && continue
            is_package_deved(m, dep_uuid) && continue
            tree_hash(frommanifest(m, dep_uuid)) === nothing && continue
            if !isfile(joinpath(storedir, get_cache_path(m, dep_uuid)...))
                return packagename(m, dep_uuid)
            end
            name = $(SYMBOLSERVER_INDEXER_MARKER)(ctx, dep_uuid, storedir, seen)
            name === nothing || return name
        end
    catch err
        @info "Could not check dependency caches of \$uuid" exception = err
    end
    return nothing
end

# Next make sure the cache is up-to-date for all of these."""

# Plain strings joined by line: triple-quoted strings would strip the leading
# indentation these must match exactly.
const SYMBOLSERVER_INDEXER_CHECK_OLD = join([
    "    if isfile(cache_path)",
    "        if is_package_deved(manifest(ctx), uuid)",
], "\n")

const SYMBOLSERVER_INDEXER_CHECK_NEW = join([
    "    uncached_dep = isfile(cache_path) ? $(SYMBOLSERVER_INDEXER_MARKER)(ctx, uuid, server.storedir) : nothing",
    "    if uncached_dep !== nothing",
    "        @info \"Package \$pk_name (\$uuid) is cached, but its dependency \$uncached_dep is not; will recache.\"",
    "        push!(packages_to_load, uuid)",
    "    elseif isfile(cache_path)",
    "        if is_package_deved(manifest(ctx), uuid)",
], "\n")

"""
    patch_symbolserver_indexer(server_jl::AbstractString) -> Bool

Apply the stale-dependency-cache patch to SymbolServer's `src/server.jl`.
Returns `true` if the file is (now) patched. Never throws.
"""
function patch_symbolserver_indexer(server_jl::AbstractString)
    try
        isfile(server_jl) || return false
        content = read(server_jl, String)
        occursin(SYMBOLSERVER_INDEXER_MARKER, content) && return true

        helper_anchor = "# Next make sure the cache is up-to-date for all of these."
        if count(helper_anchor, content) != 1 || count(SYMBOLSERVER_INDEXER_CHECK_OLD, content) != 1
            @warn "SymbolServer.jl's server.jl has changed shape; the stale dependency cache patch did not apply. Names from updated indirect dependencies may show as missing references."
            return false
        end

        patched = replace(content,
            helper_anchor => SYMBOLSERVER_INDEXER_HELPER,
            SYMBOLSERVER_INDEXER_CHECK_OLD => SYMBOLSERVER_INDEXER_CHECK_NEW)

        mode = filemode(server_jl)
        chmod(server_jl, 0o644)
        try
            write(server_jl, patched)
        finally
            chmod(server_jl, mode & 0o777)
        end
        @info "Patched SymbolServer.jl indexer to re-index packages with stale dependency caches"
        return true
    catch err
        @warn "Could not patch SymbolServer.jl's server.jl" exception = err
        return false
    end
end
