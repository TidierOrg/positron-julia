/*---------------------------------------------------------------------------------------------
 *  Copyright (C) 2024-2026 Posit Software, PBC. All rights reserved.
 *  Licensed under the Elastic License 2.0. See LICENSE.txt for license information.
 *--------------------------------------------------------------------------------------------*/

/**
 * Pure helpers for filtering "possible column name" diagnostics against the
 * columns of tables in the running Julia session. No `vscode` dependency, so
 * they can be unit tested under Node.
 *
 * The language server (scripts/languageserver/lint_filters.jl) reports a bare
 * name inside a package macro's arguments that is neither a variable nor a
 * column the file names (e.g. `colA` in `@filter(colA > 1)` when the data came
 * from a CSV) with the code below. If the name is a column of a table in the
 * session, it isn't a typo and the diagnostic is dropped.
 */

/** Diagnostic code; keep in sync with COLUMN_CODE in lint_filters.jl. */
export const POSSIBLE_COLUMN_CODE = 'PossibleColumnName';

const NAME_PATTERN = /^Missing reference: (\S+)/;

/** The shape of the parts of a `vscode.Diagnostic` used here. */
export interface DiagnosticLike {
	readonly message: string;
	readonly code?: string | number | { readonly value: string | number } | undefined;
}

function codeOf(diagnostic: DiagnosticLike): string | number | undefined {
	const code = diagnostic.code;
	if (typeof code === 'object') {
		return code.value;
	}
	return code;
}

/**
 * The name a "possible column name" diagnostic is about, or `undefined` for
 * any other diagnostic.
 */
export function possibleColumnName(diagnostic: DiagnosticLike): string | undefined {
	if (codeOf(diagnostic) !== POSSIBLE_COLUMN_CODE) {
		return undefined;
	}
	return NAME_PATTERN.exec(diagnostic.message)?.[1];
}

/**
 * Drop "possible column name" diagnostics whose name is in `columns`. Returns
 * the input array itself when nothing is dropped.
 */
export function filterColumnDiagnostics<T extends DiagnosticLike>(
	diagnostics: T[],
	columns: ReadonlySet<string>,
): T[] {
	if (columns.size === 0) {
		return diagnostics;
	}
	const kept = diagnostics.filter(d => {
		const name = possibleColumnName(d);
		return name === undefined || !columns.has(name);
	});
	return kept.length === diagnostics.length ? diagnostics : kept;
}

/** Whether any diagnostic is a "possible column name" one. */
export function hasColumnDiagnostics(diagnostics: readonly DiagnosticLike[]): boolean {
	return diagnostics.some(d => possibleColumnName(d) !== undefined);
}

/** Upper bound on column names read from the session. */
export const MAX_SESSION_COLUMNS = 50_000;

/**
 * Parse the file written by the snippet from `buildSessionColumnsSnippet`:
 * one column name per line.
 */
export function parseSessionColumns(text: string): Set<string> {
	const columns = new Set<string>();
	for (const line of text.split(/\r?\n/)) {
		if (line.length > 0) {
			columns.add(line);
			if (columns.size >= MAX_SESSION_COLUMNS) {
				break;
			}
		}
	}
	return columns;
}

/**
 * Julia code that writes the column names of every table bound to a global in
 * `Main` to `escapedPath` (already escaped for a Julia string literal), one per
 * line. Uses Tables.jl when it is loaded (DataFrames loads it); a
 * GroupedDataFrame contributes its parent's columns. Only column-access tables
 * are read, so row iterators are never consumed. Everything runs inside a
 * `let`, so nothing leaks into the user's namespace.
 */
export function buildSessionColumnsSnippet(escapedPath: string): string {
	return [
		`let io = open("${escapedPath}", "w")`,
		`  try`,
		`    T = get(Base.loaded_modules, Base.PkgId(Base.UUID("bd369af6-aec1-5ad0-b16a-f7cc5008161c"), "Tables"), nothing)`,
		`    if T !== nothing`,
		`      seen = Set{String}()`,
		`      for n in names(Main; all = true)`,
		`        startswith(string(n), '#') && continue`,
		`        isdefined(Main, n) || continue`,
		`        v = getfield(Main, n)`,
		`        (v isa Module || v isa Function || v isa Type) && continue`,
		`        try`,
		`          nameof(typeof(v)) === :GroupedDataFrame && (v = parent(v))`,
		`          (Base.invokelatest(T.istable, v) && Base.invokelatest(T.columnaccess, v)) || continue`,
		`          for c in Base.invokelatest(T.columnnames, Base.invokelatest(T.columns, v))`,
		`            s = string(c)`,
		`            s in seen && continue`,
		`            push!(seen, s)`,
		`            println(io, s)`,
		`            length(seen) >= ${MAX_SESSION_COLUMNS} && break`,
		`          end`,
		`        catch`,
		`        end`,
		`        length(seen) >= ${MAX_SESSION_COLUMNS} && break`,
		`      end`,
		`    end`,
		`  finally`,
		`    close(io)`,
		`  end`,
		`end`,
		`nothing`,
	].join('\n');
}
