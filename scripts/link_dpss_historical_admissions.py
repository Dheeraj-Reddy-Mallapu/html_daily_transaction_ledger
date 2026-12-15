"""Link older-year import drafts using unique full names plus class progression.

Uses only already resolved 2026-27 admissions and excludes duplicate source IDs.
Does not update a live database or infer IDs from serial numbers or fuzzy names.
"""
import argparse
import csv
import json
from collections import Counter, defaultdict
from pathlib import Path
from enrich_dpss_admission_numbers import normalized, write_csv

PROGRESSION = {'NUR': 'PP1', 'PP1': 'PP2', 'PP2': '1', **{str(i): str(i + 1) for i in range(1, 10)}}

def link(directory):
    path = directory / 'academic_import_2025-26.json'
    old = json.loads(path.read_text())
    current = json.loads((directory / 'academic_import_2026-27.json').read_text())
    source_report = json.loads((directory / 'conversion_report_2026-27.json').read_text())['admission_enrichment']
    duplicate_ids = source_report['duplicate_admission_numbers']
    with (directory / 'admission_number_matches.csv').open() as f:
        current_evidence = {r['student_code']: r for r in csv.DictReader(f)}
    historical_evidence_path = directory / 'admission_number_matches_2025-26.csv'
    previous = {}
    if historical_evidence_path.exists():
        with historical_evidence_path.open() as f:
            previous = {r['student_code']: r for r in csv.DictReader(f)}
    by_name = defaultdict(list)
    for student in current['Students']:
        by_name[normalized(student['student_name'])].append(student)
    old_names = Counter(normalized(s['student_name']) for s in old['Students'])
    financial_before = {sheet: [{k: v for k, v in r.items() if k != 'student_code'} for r in old[sheet]] for sheet in ['Fee_Assessments', 'Payments']}
    replacements, evidence, unresolved = {}, [], []
    for student in old['Students']:
        name = normalized(student['student_name'])
        hits = by_name[name]
        candidate = hits[0] if len(hits) == 1 else None
        if candidate and old_names[name] == 1 and candidate['admission_number'] and candidate['student_code'] not in duplicate_ids and PROGRESSION.get(student['class']) == candidate['class'] and candidate['student_code'] in current_evidence:
            code = candidate['student_code']
            source = current_evidence[code]
            original = previous.get(code, {})
            evidence.append(dict(previous_student_code=original.get('previous_student_code', student['student_code']), student_code=code,
                source_student_name=original.get('source_student_name', student['student_name']), student_name=candidate['student_name'],
                academic_year='2025-26', **{'class': student['class']}, next_academic_year='2026-27', next_class=candidate['class'],
                source_file=source['source_file'], source_sheet=source['source_sheet'], source_row=source['source_row'],
                match_rule='Unique full name in both years (ignoring punctuation and spaces), expected next class, unique confirmed 2026-27 admission'))
            replacements[student['student_code']] = code
            student['student_code'] = code
            student['admission_number'] = code
            # One canonical name per permanent identity, as required by the app.
            # Original source spelling stays in source_rows and this evidence CSV.
            student['student_name'] = candidate['student_name']
        else:
            unresolved.append(dict(student_code=student['student_code'], student_name=student['student_name'], **{'class': student['class']},
                expected_next_class=PROGRESSION.get(student['class'], ''), reason='No unique confirmed admission with matching full name and expected class progression',
                candidate_admission_numbers=';'.join(s['admission_number'] for s in hits if s['admission_number'])))
    if len({s['student_code'] for s in old['Students']}) != len(old['Students']):
        raise ValueError('Mapping would merge distinct older-year students.')
    for sheet in ['Fee_Assessments', 'Payments']:
        for row in old[sheet]:
            row['student_code'] = replacements.get(row['student_code'], row['student_code'])
    old['Review_Issues'] = [r for r in old['Review_Issues'] if not (r['field'] == 'student_code' and r['original_value'] in replacements and 'provisional identity' in r['issue'])]
    assert financial_before == {sheet: [{k: v for k, v in r.items() if k != 'student_code'} for r in old[sheet]] for sheet in financial_before}
    path.write_text(json.dumps(old, indent=2, ensure_ascii=False))
    snapshot_path = directory / 'source_rows_2025-26.json'
    snapshots = json.loads(snapshot_path.read_text())
    for row in snapshots:
        row['student_code'] = replacements.get(row['student_code'], row['student_code'])
    snapshot_path.write_text(json.dumps(snapshots, indent=2, ensure_ascii=False))
    with (directory / 'student_code_mapping.csv').open() as f:
        mapping = list(csv.DictReader(f))
    names = {s['student_code']: s['student_name'] for s in old['Students']}
    for row in mapping:
        if row['academic_year'] == '2025-26' and row['student_code'] in replacements:
            row['student_code'] = replacements[row['student_code']]
            row['admission_number'] = row['student_code']
            row['student_name'] = names[row['student_code']]
    write_csv(directory / 'student_code_mapping.csv', mapping, list(mapping[0]))
    write_csv(historical_evidence_path, evidence, ['previous_student_code','student_code','source_student_name','student_name','academic_year','class','next_academic_year','next_class','source_file','source_sheet','source_row','match_rule'])
    write_csv(directory / 'admission_number_unresolved_2025-26.csv', unresolved, ['student_code','student_name','class','expected_next_class','reason','candidate_admission_numbers'])
    # Rebuild cross-year candidates with the updated codes; resolved links no longer
    # appear in an unconfirmed-candidate list.
    groups = defaultdict(list)
    for student in old['Students'] + current['Students']:
        groups[normalized(student['student_name'])].append(student)
    candidates = []
    for group in groups.values():
        if len({s['academic_year'] for s in group}) > 1 and len({s['student_code'] for s in group}) > 1:
            for s in group:
                candidates.append(dict(student_name=s['student_name'], academic_year=s['academic_year'], student_code=s['student_code'], **{'class': s['class']}, action='Unconfirmed name candidate; verify identity and class progression before mapping.'))
    write_csv(directory / 'student_match_candidates.csv', candidates, ['student_name','academic_year','student_code','class','action'])
    report_path = directory / 'conversion_report_2025-26.json'
    report = json.loads(report_path.read_text())
    report['provisional_students'] = len(unresolved)
    report['review_issues'] = len(old['Review_Issues'])
    report['admission_enrichment'] = dict(source=source_report['source'], source_sha256=source_report['source_sha256'], matched_students=len(evidence),
        unresolved_students=len(unresolved), financial_values_changed=False, inference='Unique full name plus expected class progression to a confirmed 2026-27 identity; no fuzzy matching',
        duplicate_admission_numbers_excluded=list(duplicate_ids))
    report_path.write_text(json.dumps(report, indent=2, ensure_ascii=False))
    print(json.dumps(report['admission_enrichment'], indent=2))

if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--data-dir', type=Path, default=Path('data/DPSS'))
    link(parser.parse_args().data_dir)
