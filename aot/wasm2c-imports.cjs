// SPDX-License-Identifier: 0BSD
// Usage: node wasm2c-imports.cjs GENERATED_HEADER > imports.c
const fs = require('node:fs');
const path = require('node:path');

function generate(file) {
    const header = path.basename(file);
    if (!/^[A-Za-z0-9_.-]+\.h$/.test(header)) throw new Error('expected a C header basename');
    const lines = fs.readFileSync(file, 'utf8').split(/\r?\n/);
    const modules = new Map([
        ['ashell_v1', 'w2c_ashell__v1'],
        ['wasi_snapshot_preview1', 'w2c_wasi__snapshot__preview1'],
    ]);
    const output = [`#include "${header}"`, '#include "ashell-aot-host.h"', '#include <stdlib.h>'];
    const seen = new Set();
    for (let i = 0; i < lines.length; i++) {
        if (!lines[i].startsWith('/* import:')) continue;
        const label = lines[i].match(/^\/\* import: '([a-z0-9_]+)' '([a-z0-9_]+)' \*\/$/);
        const signature = lines[i + 1]?.match(/^(u32|void) (\w+)\(struct (\w+)\*((?:, u(?:32|64))*)\);$/);
        if (!label || !signature || modules.get(label[1]) !== signature[3] || seen.has(signature[2])) {
            throw new Error(`unsupported import on line ${i + 1}: ${lines[i]}`);
        }
        const [, module, name] = label;
        const [, result, symbol, host, args] = signature;
        const types = args.split(', ').slice(1);
        if (result === 'void' && !(module === 'wasi_snapshot_preview1' && name === 'proc_exit' && args === ', u32')) {
            throw new Error(`unsupported void import: ${module}.${name}`);
        }
        seen.add(symbol);
        const parameters = types.map((type, n) => `, ${type} a${n}`).join('');
        const values = types.length ? `(const uint64_t[]){${types.map((_, n) => `a${n}`).join(', ')}}` : 'NULL';
        output.push('', `${result} ${symbol}(struct ${host} *api${parameters}) {`);
        if (result === 'void') {
            output.push('    api->host->exit(api->host->context, a0);', '    abort();');
        } else {
            output.push(`    return api->host->call(api->host->context, "${module}", "${name}", ${values}, ${types.length});`);
        }
        output.push('}');
    }
    if (!seen.size) throw new Error('no wasm2c imports found');
    return output.join('\n') + '\n';
}

try {
    if (process.argv.length !== 3) throw new Error('usage: node wasm2c-imports.cjs GENERATED_HEADER');
    process.stdout.write(generate(process.argv[2]));
} catch (error) {
    console.error(error.message);
    process.exitCode = 1;
}
