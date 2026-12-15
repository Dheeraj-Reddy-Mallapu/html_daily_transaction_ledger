/* Values-only XLSX reader for the standard interchange sheets.
 * Uses browser ZIP decompression and XML parsing; never evaluates formulas/links.
 */
(function () {
    'use strict';
    const decoder = new TextDecoder();
    const MAX_XML = 64 * 1024 * 1024;
    async function readZip(buffer) {
        const bytes = new Uint8Array(buffer), view = new DataView(buffer);
        let end = -1;
        for (let i = bytes.length - 22; i >= Math.max(0, bytes.length - 65557); i--) {
            if (view.getUint32(i, true) === 0x06054b50) { end = i; break; }
        }
        if (end < 0) throw new Error('Not a valid XLSX ZIP archive.');
        const entries = new Map();
        let offset = view.getUint32(end + 16, true);
        const count = view.getUint16(end + 10, true);
        if (count > 10000 || view.getUint16(end + 4, true) !== 0) throw new Error('Unsupported workbook archive.');
        for (let i = 0; i < count; i++) {
            if (offset + 46 > bytes.length || view.getUint32(offset, true) !== 0x02014b50) throw new Error('Invalid ZIP directory.');
            const nameLength = view.getUint16(offset + 28, true), extra = view.getUint16(offset + 30, true), comment = view.getUint16(offset + 32, true);
            const name = decoder.decode(bytes.subarray(offset + 46, offset + 46 + nameLength));
            if (entries.has(name)) throw new Error('Duplicate ZIP entry.');
            entries.set(name, { flags: view.getUint16(offset + 8, true), method: view.getUint16(offset + 10, true), size: view.getUint32(offset + 20, true), originalSize: view.getUint32(offset + 24, true), offset: view.getUint32(offset + 42, true) });
            offset += 46 + nameLength + extra + comment;
        }
        let total = 0;
        return async function xml(name, optional = false) {
            const entry = entries.get(name);
            if (!entry) { if (optional) return null; throw new Error(`Missing XLSX component ${name}.`); }
            if ((entry.flags & 1) || entry.originalSize > MAX_XML || entry.offset + 30 > bytes.length) throw new Error('Encrypted or oversized workbook component.');
            const local = entry.offset;
            if (view.getUint32(local, true) !== 0x04034b50) throw new Error('Invalid ZIP component.');
            const start = local + 30 + view.getUint16(local + 26, true) + view.getUint16(local + 28, true);
            if (start + entry.size > bytes.length) throw new Error('Truncated XLSX component.');
            let result;
            const packed = bytes.subarray(start, start + entry.size);
            if (entry.method === 0) result = packed;
            else if (entry.method === 8) {
                if (typeof DecompressionStream === 'undefined') throw new Error('This browser cannot read Excel files. Use the equivalent JSON import file.');
                const reader = new Blob([packed]).stream().pipeThrough(new DecompressionStream('deflate-raw')).getReader();
                const chunks = []; let size = 0;
                while (true) {
                    const chunk = await reader.read();
                    if (chunk.done) break;
                    size += chunk.value.length;
                    if (size > MAX_XML) { await reader.cancel(); throw new Error('Workbook component is too large.'); }
                    chunks.push(chunk.value);
                }
                result = new Uint8Array(size); let position = 0;
                for (const chunk of chunks) { result.set(chunk, position); position += chunk.length; }
            } else throw new Error('Unsupported XLSX compression. Use the JSON package.');
            total += result.length;
            if (result.length !== entry.originalSize || total > 160 * 1024 * 1024) throw new Error('Invalid or oversized expanded workbook.');
            const source = decoder.decode(result);
            if (/<!DOCTYPE|<!ENTITY/i.test(source)) throw new Error('XML entities are not supported in import files.');
            const document = new DOMParser().parseFromString(source, 'application/xml');
            if (document.getElementsByTagName('parsererror').length) throw new Error('Invalid workbook XML.');
            return document;
        };
    }
    const nodes = (element, name) => Array.from(element.getElementsByTagNameNS('*', name));
    function pathFrom(base, relative) {
        const parts = (relative.startsWith('/') ? relative.slice(1) : `${base}/${relative}`).split('/');
        const resolved = [];
        for (const part of parts) { if (part === '..') resolved.pop(); else if (part && part !== '.') resolved.push(part); }
        return resolved.join('/');
    }
    window.readAcademicXlsx = async function (buffer) {
        const xml = await readZip(buffer);
        const workbook = await xml('xl/workbook.xml'), rels = await xml('xl/_rels/workbook.xml.rels');
        const stringXml = await xml('xl/sharedStrings.xml', true);
        const strings = stringXml ? nodes(stringXml, 'si').map(si => nodes(si, 't').map(t => t.textContent).join('')) : [];
        const paths = new Map(nodes(rels, 'Relationship').filter(r => r.getAttribute('TargetMode') !== 'External').map(r => [r.getAttribute('Id'), pathFrom('xl', r.getAttribute('Target'))]));
        const sheets = new Map(nodes(workbook, 'sheet').map(s => [s.getAttribute('name'), paths.get(s.getAttributeNS('http://schemas.openxmlformats.org/officeDocument/2006/relationships', 'id'))]));
        const epoch1904 = nodes(workbook, 'workbookPr').some(n => ['1', 'true'].includes(n.getAttribute('date1904')));
        const input = {};
        for (const [name, fields] of Object.entries(AcademicImport.columns)) {
            const path = sheets.get(name);
            if (!path) { if (name === 'Review_Issues') continue; throw new Error(`Missing ${name} sheet.`); }
            const sheet = await xml(path);
            let headers = null;
            input[name] = [];
            for (const row of nodes(sheet, 'row')) {
                const cells = new Map();
                for (const cell of nodes(row, 'c')) {
                    const address = cell.getAttribute('r');
                    const column = address?.match(/^[A-Z]+/)?.[0];
                    if (!column) throw new Error('Cell address missing.');
                    const value = nodes(cell, 'v')[0]?.textContent ?? '';
                    const type = cell.getAttribute('t');
                    cells.set(column, { formula: nodes(cell, 'f').length > 0, value: type === 's' ? strings[Number(value)] ?? '' : type === 'inlineStr' ? nodes(cell, 't').map(t => t.textContent).join('') : value, type });
                }
                if (!headers) {
                    if ([...cells.values()].some(c => c.value === fields[0])) {
                        headers = new Map([...cells].map(([col, c]) => [col, String(c.value).trim()]));
                        const required = name === 'Review_Issues' ? [] : fields.slice(0, name === 'Payments' ? 5 : 4);
                        for (const field of required) if (![...headers.values()].includes(field)) throw new Error(`${name}: missing ${field} column.`);
                    }
                    continue;
                }
                const record = {};
                for (const [column, field] of headers) {
                    const cell = cells.get(column);
                    if (cell?.formula) throw new Error(`${name} ${column}${row.getAttribute('r')}: replace formulas with reviewed values.`);
                    let value = cell?.value ?? '';
                    if (field === 'payment_date' && value !== '' && (!cell.type || cell.type === 'n') && Number.isFinite(Number(value))) {
                        const date = new Date((Number(value) - (epoch1904 ? 24107 : 25569)) * 86400000);
                        value = date.toISOString().slice(0, 10);
                    }
                    record[field] = value;
                }
                if (fields.some(f => String(record[f] ?? '').trim())) input[name].push(record);
            }
            if (!headers) throw new Error(`${name}: standard column headers not found.`);
        }
        return input;
    };
})();
