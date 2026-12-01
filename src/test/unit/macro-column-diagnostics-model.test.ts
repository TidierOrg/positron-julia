/*---------------------------------------------------------------------------------------------
 *  Copyright (C) 2024-2026 Posit Software, PBC. All rights reserved.
 *  Licensed under the Elastic License 2.0. See LICENSE.txt for license information.
 *--------------------------------------------------------------------------------------------*/

// Unit tests for filtering "possible column name" diagnostics against session
// columns. Plain Node: run with `npm run test:unit`.

import * as assert from 'assert';

import {
	buildSessionColumnsSnippet,
	filterColumnDiagnostics,
	hasColumnDiagnostics,
	parseSessionColumns,
	possibleColumnName,
	POSSIBLE_COLUMN_CODE,
	MAX_SESSION_COLUMNS,
} from '../../macro-column-diagnostics-model';

const SUFFIX = ' (not a variable, or a column named in this file or the Julia session)';

function columnHint(name: string) {
	return { message: `Missing reference: ${name}${SUFFIX}`, code: POSSIBLE_COLUMN_CODE };
}

function missingRef(name: string) {
	return { message: `Missing reference: ${name}` };
}

suite('Session column diagnostics: recognising column hints', () => {
	test('reads the name from a column hint', () => {
		assert.strictEqual(possibleColumnName(columnHint('colA')), 'colA');
		assert.strictEqual(possibleColumnName(columnHint('größe')), 'größe');
	});

	test('accepts the code in its { value } form', () => {
		const d = { message: `Missing reference: colA${SUFFIX}`, code: { value: POSSIBLE_COLUMN_CODE } };
		assert.strictEqual(possibleColumnName(d), 'colA');
	});

	test('ignores ordinary missing references and other diagnostics', () => {
		assert.strictEqual(possibleColumnName(missingRef('colA')), undefined);
		assert.strictEqual(possibleColumnName({ message: 'Missing reference: colA', code: 'MissingRef' }), undefined);
		assert.strictEqual(possibleColumnName({ message: 'Variable has been assigned but not used', code: 'UnusedBinding' }), undefined);
	});

	test('hasColumnDiagnostics', () => {
		assert.strictEqual(hasColumnDiagnostics([missingRef('x'), columnHint('y')]), true);
		assert.strictEqual(hasColumnDiagnostics([missingRef('x')]), false);
		assert.strictEqual(hasColumnDiagnostics([]), false);
	});
});

suite('Session column diagnostics: filtering', () => {
	test('drops hints for session columns and keeps the rest', () => {
		const diags = [columnHint('colA'), columnHint('colTypo'), missingRef('colA'), missingRef('undefined_fn')];
		const kept = filterColumnDiagnostics(diags, new Set(['colA', 'colB']));
		assert.deepStrictEqual(kept, [columnHint('colTypo'), missingRef('colA'), missingRef('undefined_fn')]);
	});

	test('never drops ordinary missing references, even when they match a column', () => {
		const diags = [missingRef('colA')];
		assert.deepStrictEqual(filterColumnDiagnostics(diags, new Set(['colA'])), diags);
	});

	test('returns the same array when nothing is dropped', () => {
		const diags = [columnHint('colA'), missingRef('x')];
		assert.strictEqual(filterColumnDiagnostics(diags, new Set()), diags);
		assert.strictEqual(filterColumnDiagnostics(diags, new Set(['other'])), diags);
	});
});

suite('Session column diagnostics: session query', () => {
	test('parses one column per line, skipping blanks and duplicates', () => {
		assert.deepStrictEqual([...parseSessionColumns('a\nb\r\n\nb\nc\n')], ['a', 'b', 'c']);
		assert.strictEqual(parseSessionColumns('').size, 0);
	});

	test('caps the number of columns', () => {
		const text = Array.from({ length: MAX_SESSION_COLUMNS + 10 }, (_, i) => `c${i}`).join('\n');
		assert.strictEqual(parseSessionColumns(text).size, MAX_SESSION_COLUMNS);
	});

	test('snippet writes to the given path and only reads column-access tables', () => {
		const snippet = buildSessionColumnsSnippet('/tmp/cols.txt');
		assert.ok(snippet.includes('open("/tmp/cols.txt", "w")'));
		assert.ok(snippet.includes('T.columnaccess'));
		assert.ok(snippet.startsWith('let '));
	});
});
