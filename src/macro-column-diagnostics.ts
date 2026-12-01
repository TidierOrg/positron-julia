/*---------------------------------------------------------------------------------------------
 *  Copyright (C) 2024-2026 Posit Software, PBC. All rights reserved.
 *  Licensed under the Elastic License 2.0. See LICENSE.txt for license information.
 *--------------------------------------------------------------------------------------------*/

/**
 * Drops the language server's "possible column name" diagnostics for names
 * that are columns of a table in the running Julia session.
 *
 * The language server can only see columns the code names. A column read from
 * a file (`CSV.read("data.csv", DataFrame)`) is unknown to it, so a bare use of
 * it inside a package macro (`@filter(colA > 1)`) is reported with the code
 * POSSIBLE_COLUMN_CODE. This module keeps the set of column names of every
 * table bound in the session's `Main`, refreshed after each Julia execution,
 * and filters those diagnostics through the language client's middleware.
 * When the set changes, the latest diagnostics of every document are filtered
 * again, so running the code that loads the data clears its hints.
 */

import * as fs from 'fs';
import * as os from 'os';
import * as path from 'path';
import * as crypto from 'crypto';
import * as vscode from 'vscode';
import * as positron from 'positron';
import { LOGGER } from './extension';
import { JuliaSession } from './session';
import { escapeForJulia, executeSilentAndWait } from './completions';
import {
	buildSessionColumnsSnippet,
	filterColumnDiagnostics,
	hasColumnDiagnostics,
	parseSessionColumns,
} from './macro-column-diagnostics-model';

/**
 * Long enough to wait behind user code still running in the session: the
 * query is queued after it.
 */
const COLUMNS_QUERY_TIMEOUT_MS = 5 * 60_000;

type HandleDiagnostics = (uri: vscode.Uri, diagnostics: vscode.Diagnostic[]) => void;

interface PublishedDiagnostics {
	readonly diagnostics: vscode.Diagnostic[];
	readonly next: HandleDiagnostics;
}

export class SessionColumnDiagnostics implements vscode.Disposable {
	private _columns: ReadonlySet<string> = new Set();
	/** Latest unfiltered diagnostics that contain column hints, by URI. */
	private readonly _published = new Map<string, PublishedDiagnostics>();
	private readonly _disposables: vscode.Disposable[] = [];
	private _refreshing = false;
	private _refreshAgain = false;

	constructor(private readonly _getSession: () => JuliaSession | undefined) {
		this._disposables.push(
			positron.runtime.onDidExecuteCode(event => {
				if (event.languageId === 'julia') {
					void this.refresh();
				}
			}),
			positron.runtime.onDidChangeForegroundSession(() => void this.refresh()),
		);
	}

	/**
	 * Language client middleware for `textDocument/publishDiagnostics`.
	 */
	readonly handleDiagnostics = (
		uri: vscode.Uri,
		diagnostics: vscode.Diagnostic[],
		next: HandleDiagnostics,
	): void => {
		const key = uri.toString();
		if (hasColumnDiagnostics(diagnostics)) {
			this._published.set(key, { diagnostics, next });
		} else {
			this._published.delete(key);
		}
		next(uri, filterColumnDiagnostics(diagnostics, this._columns));
	};

	/** Forget published diagnostics, e.g. when the language client restarts. */
	reset(): void {
		this._published.clear();
	}

	/**
	 * Re-read the session's column names. Calls made while a query is running
	 * coalesce into one more query after it.
	 */
	async refresh(): Promise<void> {
		if (this._refreshing) {
			this._refreshAgain = true;
			return;
		}
		this._refreshing = true;
		try {
			do {
				this._refreshAgain = false;
				this._setColumns(await this._queryColumns());
			} while (this._refreshAgain);
		} finally {
			this._refreshing = false;
		}
	}

	private async _queryColumns(): Promise<ReadonlySet<string>> {
		const session = this._getSession();
		if (!session) {
			return new Set();
		}
		const tempFile = path.join(os.tmpdir(), `positron-julia-columns-${crypto.randomUUID()}.txt`);
		try {
			await executeSilentAndWait(
				session,
				buildSessionColumnsSnippet(escapeForJulia(tempFile)),
				COLUMNS_QUERY_TIMEOUT_MS,
				undefined,
				'positron-julia-columns',
			);
			return parseSessionColumns(await fs.promises.readFile(tempFile, 'utf-8'));
		} catch (err) {
			LOGGER.debug(`Session column query failed: ${err}`);
			// Keep what we had rather than flashing hints back on.
			return this._columns;
		} finally {
			fs.promises.unlink(tempFile).catch(() => { /* ignore */ });
		}
	}

	private _setColumns(columns: ReadonlySet<string>): void {
		if (sameSet(columns, this._columns)) {
			return;
		}
		this._columns = columns;
		for (const [key, { diagnostics, next }] of this._published) {
			try {
				next(vscode.Uri.parse(key), filterColumnDiagnostics(diagnostics, columns));
			} catch (err) {
				// The client that published these has gone away.
				LOGGER.debug(`Could not refilter diagnostics for ${key}: ${err}`);
				this._published.delete(key);
			}
		}
	}

	dispose(): void {
		this._disposables.forEach(d => d.dispose());
		this._published.clear();
	}
}

function sameSet(a: ReadonlySet<string>, b: ReadonlySet<string>): boolean {
	if (a.size !== b.size) {
		return false;
	}
	for (const x of a) {
		if (!b.has(x)) {
			return false;
		}
	}
	return true;
}
