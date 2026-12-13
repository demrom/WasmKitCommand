// SPDX-License-Identifier: 0BSD
// Usage: node wasm2c-image.cjs WABT_1_0_42_BIN IMAGE.wasm SYMBOL
const { execFileSync } = require('node:child_process');
const { readFileSync } = require('node:fs');
const { createHash } = require('node:crypto');
const path = require('node:path');

function generate(bin, image, symbol) {
    if (!/^[a-z][a-z0-9]*$/.test(symbol)) throw new Error('invalid C image symbol');
    const run = (exe, args) => execFileSync(exe, args, { encoding: 'utf8', maxBuffer: 32 << 20 });
    const wat = run(path.join(bin, 'wasm2wat'), [image]);
    if (/^\s*\(start\b/m.test(wat)) throw new Error('AOT image must not have a start section');
    if (/^\s+(?:table\.(?:set|grow|fill|copy|init)|elem\.drop|data\.drop)(?:\s|$)/m.test(wat)) {
        throw new Error('AOT image mutates indexed tables or segment state');
    }
    const dump = run(path.join(bin, 'wasm-objdump'), ['-x', image]);
    const lines = dump.split('\n');
    const tables = [];
    let segment = null, section = '', elementCount = 0;
    const finishSegment = () => {
        if (segment && segment.next !== segment.limit) throw new Error('incomplete AOT element segment');
    };
    for (const line of lines) {
        const header = /^([A-Za-z]+)(?:\[\d+\])?:$/.exec(line);
        if (header) {
            finishSegment();
            section = header[1];
            segment = null;
        } else if (section === 'Table' && line.startsWith(' - ')) {
            const match = /^ - table\[(\d+)\] type=funcref initial=(\d+)(?: max=\d+)?$/.exec(line);
            if (!match || Number(match[1]) !== tables.length || Number(match[2]) > 65536) throw new Error('unsupported AOT table');
            tables.push(Array(Number(match[2])).fill('UINT32_MAX'));
        } else if (section === 'Elem' && line.startsWith(' - ')) {
            finishSegment();
            const match = /^ - segment\[(\d+)\] flags=(?:0|2) table=(\d+) count=(\d+) - init i32=(\d+)$/.exec(line);
            if (!match || Number(match[1]) !== elementCount++) throw new Error('unsupported AOT element segment');
            const [, , table, count, position] = match.map(Number);
            if (!tables[table] || position + count > tables[table].length) throw new Error('element segment exceeds its table');
            segment = { table, next: position, limit: position + count };
        } else if (section === 'Elem' && line.startsWith('  - ')) {
            const match = /^  - elem\[(\d+)\] = ref.func:(\d+)(?: .*)?$/.exec(line);
            if (!match || !segment || Number(match[1]) !== segment.next || segment.next >= segment.limit || Number(match[2]) >= 65536) {
                throw new Error('unsupported AOT element entry');
            }
            tables[segment.table][segment.next++] = match[2];
        }
    }
    finishSegment();
    const ends = [0];
    for (const table of tables) ends.push(ends.at(-1) + table.length);
    const slots = ends.at(-1);
    if (slots > 65536) throw new Error('AOT tables exceed fork budget');
    const count = name => Number(new RegExp(`^${name}\\[(\\d+)\\]:$`, 'm').exec(dump)?.[1] ?? 0);
    if (tables.length !== count('Table') || elementCount !== count('Elem')) throw new Error('incomplete AOT table description');
    const digest = createHash('sha256').update(readFileSync(image)).digest();
    const array = (type, name, values) => `static const ${type} ${symbol}_${name}[] = {${values.join(', ')}};`;
    return [
        '#include <stdint.h>',
        array('uint8_t', 'digest', [...digest]),
        array('uint32_t', 'ends', ends),
        array('uint32_t', 'functions', ends.at(-1) ? tables.flat() : ['UINT32_MAX']),
        `enum { ${symbol}_slots = ${slots}, ${symbol}_data = ${count('Data')}, ${symbol}_elements = ${count('Elem')} };`,
        '',
    ].join('\n');
}

try {
    if (process.argv.length !== 5) throw new Error('usage: node wasm2c-image.cjs WABT_BIN IMAGE.wasm SYMBOL');
    process.stdout.write(generate(...process.argv.slice(2)));
} catch (error) {
    console.error(error.message);
    process.exitCode = 1;
}
