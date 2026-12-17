-- Apply after 12 and 13. One transaction, re-runnable.
-- Nikhil Sir's rule: class, section and roll number change every academic year, and a student can
-- be in several sections in one year with a different roll number in each. Some schools or tests
-- use a special section where the roll number is the admission number (roll_from_admission).
-- Writes go only through import_academic_workbook and save_student_section_enrollment.
BEGIN;
CREATE TABLE IF NOT EXISTS public.student_section_enrollments (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 school_id uuid NOT NULL REFERENCES public.schools(id),
 student_id uuid NOT NULL REFERENCES public.students(id),
 academic_year text NOT NULL CHECK (academic_year ~ '^[0-9]{4}-[0-9]{2}$'),
 class text NOT NULL CHECK (btrim(class) <> ''),
 section text NOT NULL DEFAULT '',
 roll_number text NOT NULL CHECK (btrim(roll_number) <> '' AND roll_number !~ '[[:cntrl:]]'),
 roll_from_admission boolean NOT NULL DEFAULT false,
 status text NOT NULL DEFAULT 'active' CHECK (status IN ('active','left')),
 batch_id uuid REFERENCES public.academic_import_batches(id),
 created_at timestamptz NOT NULL DEFAULT now(),
 updated_at timestamptz NOT NULL DEFAULT now()
);
-- Roll numbers are compared without leading zeros (0012 = 12), the same way OMR import matches them.
CREATE OR REPLACE FUNCTION public.section_roll_key(p_roll text) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path=pg_catalog AS $$ SELECT coalesce(nullif(ltrim(btrim(p_roll),'0'),''),CASE WHEN btrim(p_roll)<>'' THEN '0' END) $$;
CREATE UNIQUE INDEX IF NOT EXISTS student_section_enrollments_active_roll
 ON public.student_section_enrollments(school_id,academic_year,class,section,public.section_roll_key(roll_number)) WHERE status='active';
CREATE UNIQUE INDEX IF NOT EXISTS student_section_enrollments_student
 ON public.student_section_enrollments(school_id,academic_year,class,section,student_id);
CREATE INDEX IF NOT EXISTS student_section_enrollments_student_id ON public.student_section_enrollments(student_id);
CREATE INDEX IF NOT EXISTS student_section_enrollments_batch ON public.student_section_enrollments(batch_id) WHERE batch_id IS NOT NULL;
ALTER TABLE public.student_section_enrollments ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.student_section_enrollments FROM PUBLIC,anon,authenticated;
GRANT SELECT ON public.student_section_enrollments TO authenticated;
DROP POLICY IF EXISTS student_section_enrollments_read ON public.student_section_enrollments;
CREATE POLICY student_section_enrollments_read ON public.student_section_enrollments FOR SELECT TO authenticated
 USING (school_id=public.ledger_school_id() AND public.has_ledger_access());

-- Keep rows valid: the student belongs to the school; special-section rolls are the admission number.
CREATE OR REPLACE FUNCTION public.student_section_enrollment_fill()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE v_admission text;
BEGIN
 SELECT admission_number INTO v_admission FROM public.students WHERE id=NEW.student_id AND school_id=NEW.school_id;
 IF NOT FOUND THEN RAISE EXCEPTION 'Student is not in this school'; END IF;
 NEW.class:=btrim(NEW.class); NEW.section:=btrim(coalesce(NEW.section,''));
 IF NEW.roll_from_admission THEN
  IF nullif(btrim(v_admission),'') IS NULL THEN RAISE EXCEPTION 'Student has no admission number for a roll-from-admission section'; END IF;
  NEW.roll_number:=btrim(v_admission);
 ELSE NEW.roll_number:=btrim(coalesce(NEW.roll_number,'')); END IF;
 IF NEW.roll_number='' THEN RAISE EXCEPTION 'Roll number is required'; END IF;
 NEW.updated_at:=now();
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.student_section_enrollment_fill() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS student_section_enrollment_fill ON public.student_section_enrollments;
CREATE TRIGGER student_section_enrollment_fill BEFORE INSERT OR UPDATE ON public.student_section_enrollments
 FOR EACH ROW EXECUTE FUNCTION public.student_section_enrollment_fill();

-- When an admission number changes, special-section roll numbers follow it.
CREATE OR REPLACE FUNCTION public.student_section_follow_admission()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
BEGIN
 UPDATE public.student_section_enrollments SET roll_number=NEW.admission_number
  WHERE student_id=NEW.id AND roll_from_admission;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.student_section_follow_admission() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS student_section_follow_admission ON public.students;
CREATE TRIGGER student_section_follow_admission AFTER UPDATE OF admission_number ON public.students
 FOR EACH ROW WHEN (OLD.admission_number IS DISTINCT FROM NEW.admission_number)
 EXECUTE FUNCTION public.student_section_follow_admission();

-- Existing academic import rows already carry a year and the original roll.
-- Leave conflicting roll numbers for the Ledger administrator to resolve.
WITH historical AS (
 SELECT e.school_id, s.id AS student_id, e.academic_year,
  btrim(e.details->>'class') AS class, btrim(coalesce(e.details->>'section','')) AS section,
  btrim(e.details->>'roll_number') AS roll_number, e.batch_id,
  CASE WHEN e.details->>'status'='inactive' THEN 'left' ELSE 'active' END AS status
 FROM public.academic_enrollments e
 JOIN public.students s ON s.school_id=e.school_id AND s.admission_number=e.student_code
 WHERE nullif(btrim(e.details->>'class'),'') IS NOT NULL
   AND nullif(btrim(e.details->>'roll_number'),'') IS NOT NULL
   AND e.details->>'roll_number' !~ '[[:cntrl:]]'
), counted AS (
 SELECT historical.*,
   count(*) FILTER (WHERE status='active') OVER (
    PARTITION BY school_id,academic_year,class,section,public.section_roll_key(roll_number)
   ) AS active_count
 FROM historical
)
INSERT INTO public.student_section_enrollments
 (school_id,student_id,academic_year,class,section,roll_number,batch_id,status)
SELECT school_id,student_id,academic_year,class,section,roll_number,batch_id,status
FROM counted WHERE status='left' OR active_count=1
ON CONFLICT DO NOTHING;

-- Admin form: add a section row (p_id null), or move / renumber / mark left an existing one.
CREATE OR REPLACE FUNCTION public.save_student_section_enrollment(
 p_school_id uuid,p_id uuid,p_student_id uuid,p_academic_year text,p_class text,p_section text,
 p_roll_number text,p_roll_from_admission boolean DEFAULT false,p_status text DEFAULT 'active')
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE v_row public.student_section_enrollments;
BEGIN
 IF auth.uid() IS NULL OR p_school_id IS DISTINCT FROM public.ledger_school_id() OR NOT public.has_ledger_access()
    OR NOT public.is_ledger_admin() THEN RAISE EXCEPTION 'Only a Ledger admin can change section enrollments'; END IF;
 IF coalesce(p_academic_year,'') !~ '^[0-9]{4}-[0-9]{2}$'
    OR right(p_academic_year,2)::integer <> (left(p_academic_year,4)::integer + 1) % 100 THEN
  RAISE EXCEPTION 'Invalid academic year'; END IF;
 IF nullif(btrim(p_class),'') IS NULL THEN RAISE EXCEPTION 'Class is required'; END IF;
 IF coalesce(p_status,'') NOT IN ('active','left') THEN RAISE EXCEPTION 'Status must be active or left'; END IF;
 BEGIN
  IF p_id IS NULL THEN
   INSERT INTO public.student_section_enrollments(school_id,student_id,academic_year,class,section,roll_number,roll_from_admission,status)
   VALUES(p_school_id,p_student_id,p_academic_year,p_class,coalesce(p_section,''),coalesce(p_roll_number,''),coalesce(p_roll_from_admission,false),p_status)
   RETURNING * INTO v_row;
  ELSE
   UPDATE public.student_section_enrollments SET academic_year=p_academic_year,class=p_class,section=coalesce(p_section,''),
    roll_number=coalesce(p_roll_number,''),roll_from_admission=coalesce(p_roll_from_admission,false),status=p_status
   WHERE id=p_id AND school_id=p_school_id AND student_id=p_student_id RETURNING * INTO v_row;
   IF NOT FOUND THEN RAISE EXCEPTION 'Section enrollment not found'; END IF;
  END IF;
 EXCEPTION WHEN unique_violation THEN
  RAISE EXCEPTION 'That roll number, or this student, is already in class % section % for %',p_class,coalesce(p_section,''),p_academic_year;
 END;
 RETURN to_jsonb(v_row);
END $$;
REVOKE ALL ON FUNCTION public.save_student_section_enrollment(uuid,uuid,uuid,text,text,text,text,boolean,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.save_student_section_enrollment(uuid,uuid,uuid,text,text,text,text,boolean,text) TO authenticated;

-- Workbook import (replaces 13's wrapper): several sections per student and year.
CREATE OR REPLACE FUNCTION public.import_academic_workbook(
 p_school_id uuid,p_filename text,p_payload jsonb,p_tag_prefix text DEFAULT 'Import',p_tag_date date DEFAULT CURRENT_DATE)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE v_payload jsonb; v_main jsonb:='[]'; v_extra jsonb:='[]'; v_names jsonb:='{}'; v_sections text[]:='{}'; r jsonb; v_key text; v_skey text;
 v_student uuid; v_roll text; v_from_adm boolean; v_existing public.student_section_enrollments; v_before jsonb; v_after jsonb; v_result jsonb; v_batch uuid; v_entity text; v_tag text; v_previous_setting text;
BEGIN
 IF auth.uid() IS NULL OR p_school_id IS DISTINCT FROM public.ledger_school_id() OR NOT public.has_ledger_access()
    OR NOT(public.is_ledger_accountant() OR public.is_ledger_admin()) THEN RAISE EXCEPTION 'Not authorized to import for this school'; END IF;
 IF p_tag_prefix IS NULL OR length(btrim(p_tag_prefix)) NOT BETWEEN 1 AND 80 OR p_tag_prefix ~ '[[:cntrl:]]' OR p_tag_date IS NULL THEN
  RAISE EXCEPTION 'Enter an import tag prefix (1–80 characters) and date'; END IF;
 IF jsonb_typeof(p_payload->'Students') IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'Invalid standard import payload'; END IF;
 -- A student may have several Students rows in one year (one per section). The first row is the
 -- main one (students.class/section/roll_number and academic_enrollments); every row gets a
 -- student_section_enrollments row. An exact repeat of student, year, class and section is refused.
 FOR r IN SELECT value FROM jsonb_array_elements(p_payload->'Students') LOOP
  v_key:=coalesce(r->>'student_code','')||chr(31)||coalesce(r->>'academic_year','');
  v_skey:=v_key||chr(31)||lower(btrim(coalesce(r->>'class','')))||chr(31)||lower(btrim(coalesce(r->>'section','')));
  IF v_skey=ANY(v_sections) THEN RAISE EXCEPTION 'Duplicate Students row for the same student, year and section: %',r->>'student_code'; END IF;
  v_sections:=v_sections||v_skey;
  IF lower(btrim(coalesce(r->>'roll_from_admission',''))) IN ('true','yes','y','1') THEN
   r:=jsonb_set(r,'{roll_number}',to_jsonb(r->>'student_code'));
  END IF;
  IF v_names ? v_key THEN
   IF v_names->>v_key IS DISTINCT FROM lower(regexp_replace(btrim(coalesce(r->>'student_name','')),'\s+',' ','g')) THEN
    RAISE EXCEPTION 'Student code has conflicting names: %',r->>'student_code'; END IF;
   v_extra:=v_extra||jsonb_build_array(r);
  ELSE
   v_names:=v_names||jsonb_build_object(v_key,lower(regexp_replace(btrim(coalesce(r->>'student_name','')),'\s+',' ','g')));
   v_main:=v_main||jsonb_build_array(r);
  END IF;
 END LOOP;
 v_payload:=jsonb_set(p_payload-'Section_Rows','{Students}',v_main);
 IF jsonb_array_length(v_extra)>0 THEN v_payload:=v_payload||jsonb_build_object('Section_Rows',v_extra); END IF;
 v_tag:=btrim(p_tag_prefix)||'-'||to_char(p_tag_date,'YYYY-MM-DD');
 PERFORM pg_advisory_xact_lock(hashtextextended(p_school_id::text,0));
 v_before:=public.academic_import_snapshot(p_school_id,v_payload);
 v_previous_setting:=current_setting('ledger.academic_import_write',true);
 PERFORM set_config('ledger.academic_import_write','on',true);
 v_result:=public.import_academic_workbook_core(p_school_id,p_filename,v_payload);
 PERFORM set_config('ledger.academic_import_write',coalesce(v_previous_setting,''),true);
 v_batch:=(v_result->>'id')::uuid;
 IF NOT (v_result->>'already_imported')::boolean THEN
  FOR r IN SELECT value FROM jsonb_array_elements(v_main||v_extra) LOOP
   v_from_adm:=lower(btrim(coalesce(r->>'roll_from_admission',''))) IN ('true','yes','y','1');
   v_roll:=nullif(btrim(coalesce(r->>'roll_number','')),'');
   CONTINUE WHEN v_roll IS NULL AND NOT v_from_adm;
   SELECT id INTO v_student FROM public.students WHERE school_id=p_school_id AND admission_number=r->>'student_code';
   SELECT * INTO v_existing FROM public.student_section_enrollments WHERE school_id=p_school_id AND academic_year=r->>'academic_year'
     AND class=btrim(r->>'class') AND section=btrim(coalesce(r->>'section','')) AND student_id=v_student;
   IF FOUND THEN
    IF v_existing.roll_from_admission IS DISTINCT FROM v_from_adm OR (NOT v_from_adm AND v_existing.roll_number IS DISTINCT FROM v_roll) THEN
     RAISE EXCEPTION 'Conflicting existing section enrollment: % in class % section %',r->>'student_code',r->>'class',coalesce(r->>'section','');
    END IF;
    CONTINUE;
   END IF;
   BEGIN
    INSERT INTO public.student_section_enrollments(school_id,student_id,academic_year,class,section,roll_number,roll_from_admission,status,batch_id)
    VALUES(p_school_id,v_student,r->>'academic_year',btrim(r->>'class'),btrim(coalesce(r->>'section','')),coalesce(v_roll,''),v_from_adm,
     CASE WHEN r->>'status'='inactive' THEN 'left' ELSE 'active' END,v_batch);
   EXCEPTION WHEN unique_violation THEN
    RAISE EXCEPTION 'Roll number % is already used in class % section % (%)',coalesce(v_roll,'(admission number)'),r->>'class',coalesce(r->>'section',''),r->>'academic_year';
   END;
  END LOOP;
  v_after:=public.academic_import_snapshot(p_school_id,v_payload);
  FOREACH v_entity IN ARRAY ARRAY['students','categories','student_fee_assignments'] LOOP
   INSERT INTO public.academic_import_changes(batch_id,school_id,entity,record_id,before_row,after_row)
   SELECT v_batch,p_school_id,v_entity,a->>'id',b,a
   FROM jsonb_array_elements(v_after->v_entity) a
   LEFT JOIN LATERAL (SELECT value b FROM jsonb_array_elements(v_before->v_entity) WHERE value->>'id'=a->>'id') previous ON true
   WHERE b IS NULL OR b-'updated_at' IS DISTINCT FROM a-'updated_at';
  END LOOP;
  UPDATE public.academic_import_batches SET import_tag=v_tag,tag_prefix=btrim(p_tag_prefix),tag_date=p_tag_date,cleanup_supported=true,created_at=clock_timestamp() WHERE id=v_batch;
 END IF;
 RETURN v_result||jsonb_build_object('import_tag',(SELECT import_tag FROM public.academic_import_batches WHERE id=v_batch));
END $$;
REVOKE ALL ON FUNCTION public.import_academic_workbook(uuid,text,jsonb,text,date) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.import_academic_workbook(uuid,text,jsonb,text,date) TO authenticated;

-- Cleanup (replaces 13's): section rows of the deleted imports go with them.
CREATE OR REPLACE FUNCTION public.delete_academic_imports(p_school_id uuid,p_batch_ids uuid[],p_preview boolean DEFAULT true)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE
 v_ids uuid[]; v_blockers jsonb:='[]'; v_counts jsonb; v_current jsonb; v_row record; v_fk record;
 v_condition text; v_skip text; v_exists boolean; v_before jsonb; v_after jsonb;
 v_student public.students%ROWTYPE; v_result jsonb; v_count integer;
BEGIN
 IF auth.uid() IS NULL OR p_school_id IS DISTINCT FROM public.ledger_school_id() OR NOT public.has_ledger_access()
   OR NOT(public.is_ledger_accountant() OR public.is_ledger_admin()) THEN RAISE EXCEPTION 'Not authorized to delete imports for this school'; END IF;
 IF p_preview IS NULL OR p_batch_ids IS NULL OR cardinality(p_batch_ids) NOT BETWEEN 1 AND 100 OR array_position(p_batch_ids,NULL) IS NOT NULL THEN
  RAISE EXCEPTION 'Select 1–100 imports'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(p_school_id::text,0));
 IF NOT p_preview THEN LOCK TABLE public.fee_payments,public.transactions IN SHARE MODE; END IF;
 SELECT array_agg(DISTINCT id) INTO v_ids FROM public.academic_import_batches WHERE school_id=p_school_id AND id=ANY(p_batch_ids);
 IF cardinality(v_ids) IS DISTINCT FROM (SELECT count(DISTINCT x)::int FROM unnest(p_batch_ids) x) THEN RAISE EXCEPTION 'Import not found in this school'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.academic_import_batches WHERE id=ANY(v_ids) AND deleted_at IS NULL) THEN
  RETURN jsonb_build_object('already_deleted',true,'can_delete',false,'blockers','[]'::jsonb,'counts','{}'::jsonb); END IF;
 IF EXISTS(SELECT 1 FROM public.academic_import_batches WHERE id=ANY(v_ids) AND deleted_at IS NOT NULL) THEN RAISE EXCEPTION 'Selection includes an already deleted import; refresh the list'; END IF;
 IF EXISTS(SELECT 1 FROM public.academic_import_batches WHERE id=ANY(v_ids) AND NOT cleanup_supported) THEN
  v_blockers:=v_blockers||jsonb_build_array('An older import has no ownership journal. It requires manual reconciliation.'); END IF;
 -- Compare current records against the newest selected change. Ignore sync-only timestamps.
 FOR v_row IN SELECT DISTINCT ON(c.entity,c.record_id) c.* FROM public.academic_import_changes c
  JOIN public.academic_import_batches b ON b.id=c.batch_id WHERE c.batch_id=ANY(v_ids)
  ORDER BY c.entity,c.record_id,c.change_order DESC LOOP
  EXECUTE format('SELECT to_jsonb(t) FROM public.%I t WHERE id::text=$1 AND school_id=$2 FOR UPDATE',v_row.entity) INTO v_current USING v_row.record_id,p_school_id;
  IF v_current IS NULL OR v_current-'updated_at' IS DISTINCT FROM v_row.after_row-'updated_at' THEN
   v_blockers:=v_blockers||jsonb_build_array(format('%s record %s changed after import; it will not be removed.',v_row.entity,v_row.record_id));
  END IF;
 END LOOP;
 IF EXISTS(SELECT 1 FROM public.student_section_enrollments e WHERE e.batch_id=ANY(v_ids)
    AND e.updated_at IS DISTINCT FROM e.created_at) THEN
  v_blockers:=v_blockers||jsonb_build_array('An imported section enrollment was edited after import.');
 END IF;
 -- The importer also owns its academic snapshots: detect edits before deleting them.
 FOR v_row IN SELECT e.*,b.payload FROM public.academic_enrollments e JOIN public.academic_import_batches b ON b.id=e.batch_id WHERE e.batch_id=ANY(v_ids) LOOP
  IF NOT EXISTS(SELECT 1 FROM jsonb_array_elements(v_row.payload->'Students') r WHERE r=v_row.details) THEN
   v_blockers:=v_blockers||jsonb_build_array('An imported enrollment was modified after import.'); END IF;
 END LOOP;
 FOR v_row IN SELECT a.*,b.payload FROM public.academic_import_assessments a JOIN public.academic_import_batches b ON b.id=a.batch_id WHERE a.batch_id=ANY(v_ids) LOOP
  IF NOT EXISTS(SELECT 1 FROM jsonb_array_elements(v_row.payload->'Fee_Assessments') r WHERE r=v_row.details) THEN
   v_blockers:=v_blockers||jsonb_build_array('An imported assessment was modified after import.'); END IF;
  IF EXISTS(SELECT 1 FROM public.academic_historical_payments p WHERE p.school_id=p_school_id AND p.student_code=v_row.student_code AND p.academic_year=v_row.academic_year AND lower(p.fee_head)=v_row.fee_head AND NOT(p.batch_id=ANY(v_ids))) THEN
   v_blockers:=v_blockers||jsonb_build_array('Another import has payments against a selected assessment. Select that import too.'); END IF;
 END LOOP;
 FOR v_row IN SELECT p.*,b.payload FROM public.academic_historical_payments p JOIN public.academic_import_batches b ON b.id=p.batch_id WHERE p.batch_id=ANY(v_ids) LOOP
  v_after:=jsonb_build_object('payment_key',v_row.payment_key,'student_code',v_row.student_code,'academic_year',v_row.academic_year,'fee_head',v_row.fee_head,'amount',v_row.amount,
   'term',coalesce(v_row.term,''),'receipt_number',coalesce(v_row.receipt_number,''),'payment_date',coalesce(v_row.payment_date::text,''),'payment_method',coalesce(v_row.payment_method,''),'remarks',coalesce(v_row.remarks,''));
  IF NOT EXISTS(SELECT 1 FROM jsonb_array_elements(v_row.payload->'Payments') r WHERE r=v_after) THEN
   v_blockers:=v_blockers||jsonb_build_array('An imported historical payment was modified after import.'); END IF;
 END LOOP;
 -- Check actual FK references, including shared-app tables with ON DELETE CASCADE.
 -- References to other selected, import-created rows are the only ones ignored.
 FOR v_row IN SELECT c.* FROM public.academic_import_changes c WHERE c.batch_id=ANY(v_ids) AND c.before_row IS NULL LOOP
  FOR v_fk IN SELECT co.conrelid,co.conkey,co.confkey,co.confrelid,ns.nspname child_schema,cl.relname child_table
    FROM pg_constraint co JOIN pg_class cl ON cl.oid=co.conrelid JOIN pg_namespace ns ON ns.oid=cl.relnamespace
    WHERE co.contype='f' AND co.confrelid=format('public.%I',v_row.entity)::regclass LOOP
   SELECT string_agg(format('to_jsonb(child)->>%L = $1->>%L',ca.attname,pa.attname),' AND ')
    INTO v_condition FROM unnest(v_fk.conkey,v_fk.confkey) keys(child_key,parent_key)
    JOIN pg_attribute ca ON ca.attrelid=v_fk.conrelid AND ca.attnum=keys.child_key
    JOIN pg_attribute pa ON pa.attrelid=v_fk.confrelid AND pa.attnum=keys.parent_key;
   v_skip:='';
   -- Section rows written by the selected imports are removed with them.
   IF v_fk.child_schema='public' AND v_fk.child_table='student_section_enrollments' THEN
    v_skip:=' AND NOT coalesce((to_jsonb(child)->>''batch_id'')::uuid=ANY($2),false)';
   END IF;
   IF v_fk.child_schema='public' AND v_fk.child_table IN ('students','categories','student_fee_assignments') THEN
    v_skip:=format(' AND NOT EXISTS(SELECT 1 FROM public.academic_import_changes owned WHERE owned.batch_id=ANY($2) AND owned.entity=%L AND owned.before_row IS NULL AND owned.record_id=to_jsonb(child)->>''id'')',v_fk.child_table);
   END IF;
   EXECUTE format('SELECT EXISTS(SELECT 1 FROM %I.%I child WHERE %s%s)',v_fk.child_schema,v_fk.child_table,v_condition,v_skip) INTO v_exists USING v_row.after_row,v_ids;
   IF v_exists THEN v_blockers:=v_blockers||jsonb_build_array(format('%s record %s is used by %s. Resolve the dependent records first.',v_row.entity,v_row.record_id,v_fk.child_table)); END IF;
  END LOOP;
 END LOOP;
 -- Some legacy financial tables reference category names rather than foreign keys.
 FOR v_row IN SELECT c.* FROM public.academic_import_changes c WHERE c.batch_id=ANY(v_ids) AND c.entity='categories' AND c.before_row IS NULL LOOP
  IF EXISTS(SELECT 1 FROM public.transactions t WHERE t.school_id=p_school_id AND lower(t.main_category)='fees' AND lower(t.sub_category)=lower(v_row.after_row->>'name')) THEN
   v_blockers:=v_blockers||jsonb_build_array('An import-created fee category is used by ledger transactions.'); END IF;
  IF to_regclass('public.fee_structures') IS NOT NULL THEN
   EXECUTE 'SELECT EXISTS(SELECT 1 FROM public.fee_structures WHERE school_id=$1 AND lower(fee_type)=lower($2))' INTO v_exists USING p_school_id,v_row.after_row->>'name';
   IF v_exists THEN v_blockers:=v_blockers||jsonb_build_array('An import-created fee category is used by a fee structure.'); END IF;
  END IF;
 END LOOP;
 -- Also cover legacy references when a deployment lacks foreign keys.
 IF EXISTS(SELECT 1 FROM public.academic_import_changes c JOIN public.student_fee_assignments a ON a.id::text=c.record_id
   JOIN public.fee_payments p ON p.school_id=a.school_id AND (p.fee_assignment_id=a.id OR (p.student_admission_number=a.student_id AND p.academic_year=a.academic_year AND p.fee_category_id=a.fee_category_id))
   WHERE c.batch_id=ANY(v_ids) AND c.entity='student_fee_assignments') THEN
  v_blockers:=v_blockers||jsonb_build_array('A selected fee assignment has live payment history; reverse/reconcile it before cleanup.'); END IF;
 FOR v_row IN SELECT c.*,b.created_at FROM public.academic_import_changes c JOIN public.academic_import_batches b ON b.id=c.batch_id
   WHERE c.batch_id=ANY(v_ids) AND c.entity='students' LOOP
  IF EXISTS(SELECT 1 FROM public.academic_enrollments e JOIN public.academic_import_batches b ON b.id=e.batch_id
    WHERE e.school_id=p_school_id AND e.student_code=v_row.after_row->>'admission_number' AND NOT(e.batch_id=ANY(v_ids))
     AND (v_row.before_row IS NULL OR b.created_at>v_row.created_at)) THEN
   v_blockers:=v_blockers||jsonb_build_array('A student is used by another later import. Select that import too.'); END IF;
  IF v_row.before_row IS NULL AND (EXISTS(SELECT 1 FROM public.transactions t WHERE t.school_id=p_school_id AND t.student_id::text=v_row.record_id)
     OR EXISTS(SELECT 1 FROM public.fee_payments p WHERE p.school_id=p_school_id AND (p.student_id::text=v_row.record_id OR p.student_admission_number=v_row.after_row->>'admission_number'))) THEN
   v_blockers:=v_blockers||jsonb_build_array('An import-created student has ledger/payment history and cannot be deleted.'); END IF;
 END LOOP;
 SELECT jsonb_build_object('batches',cardinality(v_ids),
  'enrollments',(SELECT count(*) FROM public.academic_enrollments WHERE batch_id=ANY(v_ids)),
  'section_enrollments',(SELECT count(*) FROM public.student_section_enrollments WHERE batch_id=ANY(v_ids)),
  'assessments',(SELECT count(*) FROM public.academic_import_assessments WHERE batch_id=ANY(v_ids)),
  'historical_payments',(SELECT count(*) FROM public.academic_historical_payments WHERE batch_id=ANY(v_ids)),
  'new_students',(SELECT count(*) FROM public.academic_import_changes WHERE batch_id=ANY(v_ids) AND entity='students' AND before_row IS NULL),
  'student_updates',(SELECT count(*) FROM public.academic_import_changes WHERE batch_id=ANY(v_ids) AND entity='students' AND before_row IS NOT NULL),
  'new_fee_assignments',(SELECT count(*) FROM public.academic_import_changes WHERE batch_id=ANY(v_ids) AND entity='student_fee_assignments' AND before_row IS NULL),
  'new_categories',(SELECT count(*) FROM public.academic_import_changes WHERE batch_id=ANY(v_ids) AND entity='categories' AND before_row IS NULL)) INTO v_counts;
 v_result:=jsonb_build_object('can_delete',jsonb_array_length(v_blockers)=0,'counts',v_counts,'blockers',v_blockers);
 IF p_preview THEN RETURN v_result; END IF;
 IF jsonb_array_length(v_blockers)>0 THEN RAISE EXCEPTION 'Cleanup blocked: %',v_blockers; END IF;
 v_result:=v_result||jsonb_build_object(
  'removed_student_codes',coalesce((SELECT jsonb_agg(after_row->>'admission_number') FROM public.academic_import_changes WHERE batch_id=ANY(v_ids) AND entity='students' AND before_row IS NULL),'[]'::jsonb),
  'removed_assignment_ids',coalesce((SELECT jsonb_agg(record_id) FROM public.academic_import_changes WHERE batch_id=ANY(v_ids) AND entity='student_fee_assignments' AND before_row IS NULL),'[]'::jsonb),
  'removed_category_ids',coalesce((SELECT jsonb_agg(record_id) FROM public.academic_import_changes WHERE batch_id=ANY(v_ids) AND entity='categories' AND before_row IS NULL),'[]'::jsonb));
 DELETE FROM public.academic_historical_payments WHERE batch_id=ANY(v_ids);
 DELETE FROM public.academic_import_assessments WHERE batch_id=ANY(v_ids);
 DELETE FROM public.academic_enrollments WHERE batch_id=ANY(v_ids);
 DELETE FROM public.student_section_enrollments WHERE batch_id=ANY(v_ids);
 -- Reverse changes in dependency order and, for the same record, newest first.
 FOR v_row IN SELECT c.* FROM public.academic_import_changes c JOIN public.academic_import_batches b ON b.id=c.batch_id WHERE c.batch_id=ANY(v_ids)
  ORDER BY CASE c.entity WHEN 'student_fee_assignments' THEN 1 WHEN 'students' THEN 2 ELSE 3 END,c.change_order DESC LOOP
  EXECUTE format('SELECT to_jsonb(t) FROM public.%I t WHERE id::text=$1 AND school_id=$2 FOR UPDATE',v_row.entity) INTO v_current USING v_row.record_id,p_school_id;
  IF v_current IS NULL OR v_current-'updated_at' IS DISTINCT FROM v_row.after_row-'updated_at' THEN RAISE EXCEPTION 'Record changed during cleanup; nothing was deleted'; END IF;
  IF v_row.before_row IS NULL THEN
   EXECUTE format('DELETE FROM public.%I WHERE id::text=$1 AND school_id=$2',v_row.entity) USING v_row.record_id,p_school_id;
  ELSIF v_row.entity='students' THEN
   SELECT * INTO v_student FROM jsonb_populate_record(NULL::public.students,v_row.before_row);
   UPDATE public.students SET class=v_student.class,section=v_student.section,roll_number=v_student.roll_number,status=v_student.status WHERE id=v_student.id AND school_id=p_school_id;
  ELSE RAISE EXCEPTION 'Unsupported restoration; nothing was deleted'; END IF;
 END LOOP;
 UPDATE public.academic_import_batches SET deleted_at=clock_timestamp(),deleted_by=auth.uid() WHERE id=ANY(v_ids);
 RETURN v_result||jsonb_build_object('deleted',true,'restored_students',coalesce((SELECT jsonb_agg(to_jsonb(s)) FROM public.students s
  WHERE s.school_id=p_school_id AND EXISTS(SELECT 1 FROM public.academic_import_changes c WHERE c.batch_id=ANY(v_ids) AND c.entity='students' AND c.before_row IS NOT NULL AND c.record_id=s.id::text)),'[]'::jsonb));
END $$;
REVOKE ALL ON FUNCTION public.delete_academic_imports(uuid,uuid[],boolean) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.delete_academic_imports(uuid,uuid[],boolean) TO authenticated;
NOTIFY pgrst, 'reload schema';
COMMIT;
