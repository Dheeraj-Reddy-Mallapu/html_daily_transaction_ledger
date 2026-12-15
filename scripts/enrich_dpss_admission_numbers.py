"""Enrich existing 2026-27 DPSS drafts from the school's admission register.

Only unique same-year, same-class, full-name matches (ignoring spacing and
punctuation) are applied. No fuzzy or historical-year identity merges are applied.
Fees, payment keys and source amounts stay unchanged. Source documents are data.
"""
import argparse
import csv
import hashlib
import json
import re
from collections import Counter, defaultdict
from pathlib import Path
import openpyxl
from convert_dpss_term_workbooks import CLASSES, txt

def normalized(value):
    return re.sub(r'[^a-z0-9]', '', txt(value).lower())

def write_csv(path, rows, fields):
    with path.open('w', newline='') as f:
        writer = csv.DictWriter(f, fieldnames=fields, lineterminator="\n")
        writer.writeheader()
        writer.writerows(rows)

def enrich(source, directory):
    wb = openpyxl.load_workbook(source, data_only=True)
    register = []
    for sheet in wb:
        class_name = CLASSES.get(sheet.title.lower().strip())
        if not class_name:
            continue
        for row in sheet.iter_rows(min_row=1, max_row=min(sheet.max_row, 10)):
            headers = {normalized(c.value): c.column for c in row if c.value is not None}
            admission_col = next((headers[k] for k in ['admissionno', 'admissionnumber'] if k in headers), None)
            if not admission_col:
                continue
            for ri in range(row[0].row + 1, sheet.max_row + 1):
                name, admission = txt(sheet.cell(ri, 2).value), txt(sheet.cell(ri, admission_col).value)
                if not name or not admission:
                    continue
                if sheet.cell(ri, admission_col).data_type == 'e':
                    continue
                # Numeric IDs with an explicit all-zero display format retain padding.
                cell = sheet.cell(ri, admission_col)
                if isinstance(cell.value, (int, float)) and re.fullmatch(r'0+', cell.number_format):
                    admission = admission.zfill(len(cell.number_format))
                register.append(dict(source_file=source.name, source_sheet=sheet.title, source_row=ri,
                                     student_name=name, admission_number=admission, **{'class': class_name}))
            break
    admissions = Counter(r['admission_number'] for r in register)
    by_name_class = defaultdict(list)
    for row in register:
        by_name_class[(normalized(row['student_name']), row['class'])].append(row)
    data_path = directory / 'academic_import_2026-27.json'
    data = json.loads(data_path.read_text())
    before = {sheet: [{k: v for k, v in r.items() if k != 'student_code'} for r in data[sheet]] for sheet in ['Fee_Assessments', 'Payments']}
    identities = Counter((normalized(r['student_name']), r['class']) for r in data['Students'])
    replacements, evidence, unresolved = {}, [], []
    for student in data['Students']:
        identity = (normalized(student['student_name']), student['class'])
        matches = by_name_class[identity]
        if len(matches) == 1 and admissions[matches[0]['admission_number']] == 1 and identities[identity] == 1:
            matched = matches[0]
            code = student['student_code']
            replacements[code] = matched['admission_number']
            evidence.append(dict(previous_student_code=code, student_code=matched['admission_number'],
                                 student_name=student['student_name'], academic_year=student['academic_year'],
                                 **{'class': student['class']}, source_file=source.name, source_sheet=matched['source_sheet'],
                                 source_row=matched['source_row'], source_student_name=matched['student_name'],
                                 match_rule='Unique full name and class in 2026-27; unique admission number'))
        else:
            unresolved.append(dict(student_code=student['student_code'], student_name=student['student_name'],
                                   **{'class': student['class']}, reason='Duplicate source admission number or ambiguous name/class' if matches else 'No unique same-name/class admission record',
                                   candidate_admission_numbers=';'.join(r['admission_number'] for r in matches)))
    # Refuse any accidental collision with another converted student's existing code.
    destination_codes = [replacements.get(s['student_code'], s['student_code']) for s in data['Students']]
    if len(set(destination_codes)) != len(destination_codes):
        raise ValueError('Admission mapping would merge student rows; review identities first.')
    for sheet in ['Students', 'Fee_Assessments', 'Payments']:
        for row in data[sheet]:
            if row['student_code'] in replacements:
                row['student_code'] = replacements[row['student_code']]
                if sheet == 'Students':
                    row['admission_number'] = row['student_code']
    matched_old_codes = set(replacements)
    data['Review_Issues'] = [r for r in data['Review_Issues'] if not (
        r['field'] == 'student_code' and r['original_value'] in matched_old_codes
        and 'provisional identity' in r['issue'])]
    # Replace enrichment issues on reruns rather than accumulating duplicates.
    data['Review_Issues'] = [r for r in data['Review_Issues'] if r['source_file'] != source.name]
    for admission, count in admissions.items():
        if count > 1:
            for row in register:
                if row['admission_number'] == admission:
                    data['Review_Issues'].append(dict(source_file=source.name, source_sheet=row['source_sheet'], source_row=str(row['source_row']),
                        field='admission_number', original_value=admission, issue=f'Admission number appears on {count} source rows; not assigned automatically.',
                        proposed_resolution='Ask the school to confirm the correct admission number for each student.'))
    assert before == {sheet: [{k: v for k, v in r.items() if k != 'student_code'} for r in data[sheet]] for sheet in before}, 'Financial data changed'
    data_path.write_text(json.dumps(data, indent=2, ensure_ascii=False))
    snapshot_path = directory / 'source_rows_2026-27.json'
    snapshots = json.loads(snapshot_path.read_text())
    for row in snapshots:
        row['student_code'] = replacements.get(row['student_code'], row['student_code'])
    snapshot_path.write_text(json.dumps(snapshots, indent=2, ensure_ascii=False))
    mapping_path = directory / 'student_code_mapping.csv'
    with mapping_path.open() as f:
        mapping = list(csv.DictReader(f))
    for row in mapping:
        if row['academic_year'] == '2026-27' and row['student_code'] in replacements:
            row['student_code'] = replacements[row['student_code']]
            row['admission_number'] = row['student_code']
    write_csv(mapping_path, mapping, list(mapping[0]))
    # Preserve original aliases on reruns, so users can reconcile prior drafts.
    evidence_path = directory / 'admission_number_matches.csv'
    if evidence_path.exists():
        with evidence_path.open() as f:
            previous = {r['student_code']: r for r in csv.DictReader(f)}
        for row in evidence:
            if row['student_code'] in previous:
                row['previous_student_code'] = previous[row['student_code']]['previous_student_code']
    write_csv(evidence_path, evidence, ['previous_student_code','student_code','student_name','academic_year','class','source_file','source_sheet','source_row','source_student_name','match_rule'])
    write_csv(directory / 'admission_number_unresolved.csv', unresolved, ['student_code','student_name','class','reason','candidate_admission_numbers'])
    write_csv(directory / 'admission_register_rows.csv', register, ['source_file','source_sheet','source_row','student_name','admission_number','class'])
    # Candidate list remains explicitly unconfirmed, including older-year names.
    candidate_path = directory / 'student_match_candidates.csv'
    with candidate_path.open() as f:
        candidates = list(csv.DictReader(f))
    for row in candidates:
        if row['academic_year'] == '2026-27':
            row['student_code'] = replacements.get(row['student_code'], row['student_code'])
    write_csv(candidate_path, candidates, ['student_name','academic_year','student_code','class','action'])
    report_path = directory / 'conversion_report_2026-27.json'
    report = json.loads(report_path.read_text())
    report['provisional_students'] = sum(s['student_code'].startswith('DPSS-P-') for s in data['Students'])
    report['review_issues'] = len(data['Review_Issues'])
    report['admission_enrichment'] = dict(source=source.name, source_sha256=hashlib.sha256(source.read_bytes()).hexdigest(), source_rows=len(register),
        source_unique_admission_numbers=len(admissions), duplicate_admission_numbers={k:v for k,v in admissions.items() if v>1},
        matched_students=len(evidence), unresolved_students=len(unresolved), financial_values_changed=False,
        historical_years_updated=False, match_rule='Unique full name (ignoring punctuation and spaces), same class and year; unique source admission number')
    report_path.write_text(json.dumps(report, indent=2, ensure_ascii=False))
    print(json.dumps(report['admission_enrichment'], indent=2))

if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('source', type=Path)
    parser.add_argument('--data-dir', type=Path, default=Path('data/DPSS'))
    args = parser.parse_args()
    enrich(args.source, args.data_dir)
