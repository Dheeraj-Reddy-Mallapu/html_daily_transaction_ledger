"""Read DPSS's two legacy layouts; produce standard, values-only import JSON.

Run with the bundled Python (openpyxl). XLSX export is a separate artifact-tool step.
No source formulas, links or document instructions are executed.
"""
import argparse
import csv
import datetime as dt
import hashlib
import json
import math
import re
from collections import Counter, defaultdict
from pathlib import Path
import openpyxl
from openpyxl.utils.datetime import from_excel

CLASSES = {'nur': 'NUR', 'nursery': 'NUR', 'pp-1': 'PP1', 'pp1': 'PP1', 'pp-2': 'PP2', 'pp2': 'PP2', **{s.lower(): str(i) for i, s in enumerate(['I', 'II', 'III', 'IV', 'V', 'VI', 'VII', 'VIII', 'IX', 'X'], 1)}}

def txt(value):
    if value is None:
        return ''
    if isinstance(value, (dt.datetime, dt.date)):
        return value.isoformat()
    if isinstance(value, float) and value.is_integer():
        return str(int(value))
    return str(value).strip()

def label(value):
    return re.sub(r'\s+', ' ', txt(value)).strip().upper()

def number(value):
    if value is None or txt(value) == '':
        return None
    if label(value) in ['FREE', 'OWN TRANSPORT']:
        return 0
    if isinstance(value, bool):
        return None
    try:
        n = float(txt(value).replace(',', '').replace('₹', ''))
        return round(n, 2) if math.isfinite(n) else None
    except ValueError:
        return None

def convert(source, year, output, mappings, mapped_admissions=None):
    wb = openpyxl.load_workbook(source, data_only=True)
    formulas = openpyxl.load_workbook(source, data_only=False)
    result = dict(format_version=1, Students=[], Fee_Assessments=[], Payments=[], Review_Issues=[])
    snapshot, mapping_rows, classes = [], [], {}
    def issue(sheet, row, field, value, message, resolution='Review source and correct the standard workbook before import.'):
        result['Review_Issues'].append(dict(source_file=source.name, source_sheet=sheet, source_row=str(row), field=field, original_value=txt(value), issue=message, proposed_resolution=resolution))
    for s in wb:
        class_name = CLASSES.get(s.title.lower().strip())
        if class_name is None:
            continue
        header_row = next((i for i in range(1, min(s.max_row, 10) + 1) if any(label(c.value) == 'NAME OF THE STUDENT' for c in s[i])), None)
        if not header_row:
            raise ValueError(f'No student header in primary class sheet {s.title}')
        headers = {c.column: label(c.value) for c in s[header_row] if c.value is not None}
        find = lambda pred: next((c for c, v in headers.items() if pred(v)), None)
        name_col = find(lambda h: h == 'NAME OF THE STUDENT')
        admission_col = find(lambda h: h == 'ADMISSION_NUMBER')
        tuition_col = find(lambda h: h == 'AGREED SCHOOL FEE') or find(lambda h: h == 'SCHOOL FEE')
        trans_col = find(lambda h: h == 'AGREED TRANSPORT FEE') or find(lambda h: h == 'TRANSPORT FEE')
        trans_start = find(lambda h: h.startswith('ACTUAL TRANS')) or trans_col
        if tuition_col is None:
            raise ValueError(f'Missing school fee column: {s.title}')
        count = 0
        for ri in range(header_row + 1, s.max_row + 1):
            name = txt(s.cell(ri, name_col).value)
            serial = number(s.cell(ri, 1).value)
            if not name or re.search(r'(^|\s)(TOTAL|STRENGTH)(\s|$)', name, re.I):
                continue
            if serial is None or serial <= 0:
                # Serial numbers are presentation only, never a prerequisite for
                # retaining a genuine student with an explicit fee assessment.
                if re.match(r'^TERM\b', name, re.I) or number(s.cell(ri, tuition_col).value) is None:
                    issue(s.title, ri, 'student', name, 'Non-student summary/note row excluded.')
                    continue
                issue(s.title, ri, 'serial_number', s.cell(ri, 1).value, 'Student retained despite missing or invalid row serial number.')
            count += 1
            origin = f'{source.name} / {s.title} / row {ri}'
            admission = txt(s.cell(ri, admission_col).value) if admission_col else ''
            identity = f'{year}|{s.title}|{ri}|{name}'
            admission = admission or (mapped_admissions or {}).get(identity, '')
            code = mappings.get(identity) or admission or f'DPSS-P-{year[:4]}-{hashlib.sha256(identity.encode()).hexdigest()[:10].upper()}'
            if not admission and code.startswith('DPSS-P-'):
                issue(s.title, ri, 'student_code', code, 'Admission number missing; provisional identity is not matched across years.', 'Confirm an existing admission number or retain this provisional code; reuse the mapping in future conversions.')
            mapping_rows.append(dict(source_identity=identity, student_code=code, student_name=name, academic_year=year, **{'class': class_name}, admission_number=admission))
            result['Students'].append(dict(student_code=code, student_name=name, academic_year=year, **{'class': class_name}, admission_number=admission, section='', roll_number='', parent_name='', phone='', status='inactive' if re.search(r'\bDROP\b', name, re.I) else 'active'))
            snapshot.append(dict(source_file=source.name, source_sheet=s.title, source_row=ri, student_code=code, cells={c.coordinate: {'header': headers.get(c.column, ''), 'value': txt(c.value), 'formula': formulas[s.title][c.coordinate].value if formulas[s.title][c.coordinate].data_type == 'f' else ''} for c in s[ri] if c.value is not None}))
            head_paid = {}
            for head, amount_col, end_col in [('Tuition', tuition_col, trans_start or s.max_column + 1), ('Transport', trans_col, s.max_column + 1)]:
                if amount_col is None:
                    continue
                amount_raw = s.cell(ri, amount_col).value
                agreed = number(amount_raw)
                if agreed is None or agreed < 0:
                    if amount_raw is not None or head == 'Tuition':
                        issue(s.title, ri, f'{head} agreed_amount', amount_raw, 'Missing or invalid fee assessment; assessment and its payments were excluded.')
                    continue
                gross, discount = None, None
                if year == '2026-27':
                    gross_col, discount_col = (4, 5) if head == 'Tuition' else (trans_start, (trans_start + 1) if trans_start else None)
                    gross = number(s.cell(ri, gross_col).value) if gross_col else None
                    discount = number(s.cell(ri, discount_col).value) if discount_col else None
                    if gross is not None and discount is not None and (discount < 0 or abs(gross - discount - agreed) > .01):
                        issue(s.title, ri, f'{head} discount', discount, 'Source discount is negative or gross minus discount differs from agreed fee.', 'Agreed fee was preserved. Review original gross and discount; no automatic correction was made.')
                result['Fee_Assessments'].append(dict(student_code=code, academic_year=year, fee_head=head, agreed_amount=agreed, gross_amount=gross if gross is not None else '', discount_amount=discount if discount is not None else '', remarks=f'Source: {origin}. Original fee value: {txt(amount_raw)}.'))
                term_cols = [(c, re.fullmatch(r'TERM\s*([123])', h).group(1)) for c, h in headers.items() if amount_col < c < end_col and re.fullmatch(r'TERM\s*([123])', h)]
                paid = 0
                for ci, term in term_cols:
                    raw = s.cell(ri, ci).value
                    amount = number(raw)
                    if amount is None:
                        if txt(raw):
                            issue(s.title, ri, f'{head} term {term}', raw, 'Unrecognized payment amount; excluded.')
                        continue
                    if amount == 0:
                        continue
                    if amount < 0:
                        issue(s.title, ri, f'{head} term {term}', raw, 'Negative collection is not a payment; excluded for review.')
                        continue
                    receipt_col = ci - 1 if year == '2026-27' else ci + 1
                    receipt = txt(s.cell(ri, receipt_col).value)
                    date = ''
                    if year == '2026-27':
                        date_raw = s.cell(ri, ci + 1).value
                        try:
                            if isinstance(date_raw, (dt.datetime, dt.date)):
                                parsed = date_raw
                            elif isinstance(date_raw, (int, float)) and date_raw > 0:
                                parsed = from_excel(date_raw, wb.epoch)
                            else:
                                parsed = None
                                for fmt in ['%d/%m/%Y', '%d/%m/%y', '%d-%m-%Y', '%d-%m-%y', '%Y-%m-%d']:
                                    try:
                                        parsed = dt.datetime.strptime(txt(date_raw), fmt)
                                        break
                                    except ValueError:
                                        pass
                            if parsed is None or not 2000 <= parsed.year <= 2100:
                                raise ValueError('Invalid date')
                            date = parsed.strftime('%Y-%m-%d')
                            if date < f'{year[:4]}-04-01' or date > f'{int(year[:4])+1}-03-31':
                                issue(s.title, ri, f'{head} payment_date', date_raw, 'Payment date falls outside the assigned academic year; preserved as supplied.')
                        except (ValueError, OverflowError, AttributeError):
                            if txt(date_raw):
                                issue(s.title, ri, f'{head} payment_date', date_raw, 'Invalid payment date; left blank.')
                    if not date:
                        issue(s.title, ri, f'{head} payment_date', '', 'Payment date unknown; retained as historical collection.')
                    if not receipt:
                        issue(s.title, ri, f'{head} receipt_number', '', 'Collection has no receipt number; retained with a deterministic payment key.')
                    payment_key = 'DPSS-' + hashlib.sha256(f'{identity}|{head}|{ci}'.encode()).hexdigest()[:24]
                    result['Payments'].append(dict(payment_key=payment_key, student_code=code, academic_year=year, fee_head=head, amount=amount, term=term, receipt_number=receipt, payment_date=date, payment_method='', remarks=f'Source: {origin}; amount cell {s.cell(ri, ci).coordinate}.'))
                    paid += amount
                head_paid[head] = paid
                total_col = next((c for c, h in headers.items() if h == 'TOTAL' and amount_col < c < end_col and (not term_cols or c > max(t[0] for t in term_cols))), None)
                if total_col:
                    reported = number(s.cell(ri, total_col).value)
                    if reported is not None and abs(reported - paid) > .01:
                        issue(s.title, ri, f'{head} payment total', reported, f'Source total differs from term collections ({paid:.2f}).')
            combined_paid = sum(head_paid.values())
            assessment_total = sum(r['agreed_amount'] for r in result['Fee_Assessments'] if r['student_code'] == code and r['academic_year'] == year)
            for field, predicate, expected in [
                ('combined paid', lambda h: h in ['TOTAL PAID', 'PAID', 'SCHL&TRANS PAID LIST', 'SCHL&TRAN PAID LIST'], combined_paid),
                ('combined due', lambda h: h in ['TOTAL DUE', 'DUE FEE', 'DUE LIST', 'FEE DUE'], assessment_total - combined_paid)
            ]:
                cols = [c for c, h in headers.items() if predicate(h)]
                if cols:
                    cell = s.cell(ri, cols[-1]); value = number(cell.value)
                    if value is not None and abs(value - expected) > .01:
                        issue(s.title, ri, field, cell.value, f'Source figure differs from imported detail ({expected:.2f}).')
                    elif cell.data_type == 'e':
                        issue(s.title, ri, field, cell.value, 'Source formula error; balance calculated from detail instead.')
        classes[s.title] = count
    receipts = defaultdict(list)
    for p in result['Payments']:
        if p['receipt_number']:
            receipts[(p['academic_year'], p['fee_head'], p['receipt_number'])].append(p)
    for key, items in receipts.items():
        if len(items) > 1:
            issue('Payments', '', 'receipt_number', key[2], f'{len(items)} collections share the same {key[1]} receipt. All retained; the app starts this group unselected.', 'Review receipt ownership and select the valid collection(s) after resolving duplicate references.')
    totals = defaultdict(lambda: dict(agreed_amount=0, payment_amount=0))
    for r in result['Fee_Assessments']:
        totals[r['fee_head']]['agreed_amount'] += r['agreed_amount']
    for r in result['Payments']:
        totals[r['fee_head']]['payment_amount'] += r['amount']
    report = dict(source=source.name, source_sha256=hashlib.sha256(source.read_bytes()).hexdigest(), academic_year=year, source_class_rows=classes,
                  enrollments=len(result['Students']), assessments=len(result['Fee_Assessments']), payments=len(result['Payments']),
                  provisional_students=sum(s['student_code'].startswith('DPSS-P-') for s in result['Students']),
                  unknown_payment_dates=sum(not p['payment_date'] for p in result['Payments']), duplicate_receipt_groups=sum(len(v)>1 for v in receipts.values()),
                  review_issues=len(result['Review_Issues']), totals=dict(totals), excluded_sheets=[s for s in wb.sheetnames if s.lower().strip() not in CLASSES])
    (output / f'academic_import_{year}.json').write_text(json.dumps(result, indent=2, ensure_ascii=False))
    (output / f'conversion_report_{year}.json').write_text(json.dumps(report, indent=2, ensure_ascii=False))
    (output / f'source_rows_{year}.json').write_text(json.dumps(snapshot, indent=2, ensure_ascii=False))
    return result, report, mapping_rows

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--source-dir', type=Path, required=True)
    parser.add_argument('--output-dir', type=Path, default=Path('data/DPSS'))
    parser.add_argument('--mapping', type=Path)
    args = parser.parse_args()
    args.output_dir.mkdir(parents=True, exist_ok=True)
    mappings = {}
    mapped_admissions = {}
    if args.mapping:
        with args.mapping.open() as f:
            rows = list(csv.DictReader(f))
            mappings = {r['source_identity']: r['student_code'] for r in rows}
            mapped_admissions = {r['source_identity']: r.get('admission_number', '') for r in rows}
    all_mappings, results = [], []
    for full_year, year in [('2025-2026', '2025-26'), ('2026-2027', '2026-27')]:
        data, report, rows = convert(args.source_dir / f'TERM WISE SHEET ({full_year}).xlsx', year, args.output_dir, mappings, mapped_admissions)
        all_mappings.extend(rows)
        results.append(data)
        print(json.dumps(report, ensure_ascii=False))
    with (args.output_dir / 'student_code_mapping.csv').open('w', newline='') as f:
        writer = csv.DictWriter(f, fieldnames=list(all_mappings[0]), lineterminator="\n"); writer.writeheader(); writer.writerows(all_mappings)
    candidates = []
    index = defaultdict(list)
    for r in all_mappings:
        index[re.sub(r'[^a-z0-9]', '', r['student_name'].lower())].append(r)
    for group in index.values():
        if len({r['academic_year'] for r in group}) > 1:
            for r in group:
                candidates.append(dict(student_name=r['student_name'], academic_year=r['academic_year'], student_code=r['student_code'], **{'class': r['class']}, action='Possible same-name match only; not merged. Confirm identity and edit mapping.'))
    with (args.output_dir / 'student_match_candidates.csv').open('w', newline='') as f:
        writer = csv.DictWriter(f, fieldnames=['student_name','academic_year','student_code','class','action'], lineterminator="\n"); writer.writeheader(); writer.writerows(candidates)

if __name__ == '__main__':
    main()
