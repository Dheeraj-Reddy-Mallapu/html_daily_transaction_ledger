-- Apply after 12. Tags and ownership journals support reviewed bulk cleanup.
BEGIN;
ALTER TABLE public.academic_import_batches
 ADD COLUMN IF NOT EXISTS import_tag text,
 ADD COLUMN IF NOT EXISTS tag_prefix text,
 ADD COLUMN IF NOT EXISTS tag_date date,
 ADD COLUMN IF NOT EXISTS cleanup_supported boolean NOT NULL DEFAULT false,
 ADD COLUMN IF NOT EXISTS deleted_at timestamptz,
 ADD COLUMN IF NOT EXISTS deleted_by uuid;
UPDATE public.academic_import_batches
 SET import_tag='Legacy-'||created_at::date::text, tag_prefix='Legacy', tag_date=created_at::date
 WHERE import_tag IS NULL;
ALTER TABLE public.academic_import_batches DROP CONSTRAINT IF EXISTS academic_import_batches_school_id_fingerprint_key;
CREATE UNIQUE INDEX IF NOT EXISTS academic_import_batches_active_fingerprint
 ON public.academic_import_batches(school_id,fingerprint) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS academic_import_batches_tag ON public.academic_import_batches(school_id,import_tag) WHERE deleted_at IS NULL;

CREATE TABLE IF NOT EXISTS public.academic_import_changes (
 batch_id uuid NOT NULL REFERENCES public.academic_import_batches(id),
 school_id uuid NOT NULL REFERENCES public.schools(id),
 entity text NOT NULL CHECK(entity IN ('students','categories','student_fee_assignments')),
 record_id text NOT NULL, before_row jsonb, after_row jsonb NOT NULL,
 change_order bigint GENERATED ALWAYS AS IDENTITY UNIQUE,
 PRIMARY KEY(batch_id,entity,record_id)
);
ALTER TABLE public.academic_import_changes ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.academic_import_changes FROM PUBLIC,anon,authenticated;
GRANT SELECT ON public.academic_import_changes TO authenticated;
DROP POLICY IF EXISTS academic_import_changes_read ON public.academic_import_changes;
CREATE POLICY academic_import_changes_read ON public.academic_import_changes FOR SELECT TO authenticated
 USING(school_id=public.ledger_school_id() AND public.has_ledger_access());

CREATE OR REPLACE FUNCTION public.academic_import_record_key(p_entity text,p_row jsonb)
RETURNS jsonb LANGUAGE sql IMMUTABLE SET search_path=public,pg_temp AS $$
 SELECT CASE p_entity
 WHEN 'students' THEN jsonb_build_array(p_row->>'school_id',p_row->>'admission_number')
 WHEN 'categories' THEN jsonb_build_array(p_row->>'school_id',lower(p_row->>'name'),p_row->>'parent_id')
 WHEN 'student_fee_assignments' THEN jsonb_build_array(p_row->>'school_id',p_row->>'student_id',p_row->>'academic_year',p_row->>'fee_category_id') END;
$$;
REVOKE ALL ON FUNCTION public.academic_import_record_key(text,jsonb) FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.guard_deleted_academic_import()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE v_key jsonb;
BEGIN
 IF current_setting('ledger.academic_import_write',true)='on' THEN RETURN NEW; END IF;
 v_key:=public.academic_import_record_key(TG_TABLE_NAME,to_jsonb(NEW));
 IF EXISTS(SELECT 1 FROM public.academic_import_changes c JOIN public.academic_import_batches b ON b.id=c.batch_id
   WHERE b.deleted_at IS NOT NULL AND c.before_row IS NULL AND c.entity=TG_TABLE_NAME AND public.academic_import_record_key(c.entity,c.after_row)=v_key)
   AND NOT EXISTS(SELECT 1 FROM public.academic_import_changes c JOIN public.academic_import_batches b ON b.id=c.batch_id
   WHERE b.deleted_at IS NULL AND c.before_row IS NULL AND c.entity=TG_TABLE_NAME AND public.academic_import_record_key(c.entity,c.after_row)=v_key) THEN
  RAISE EXCEPTION 'Deleted import record cannot be restored by stale sync. Reimport it through the tagged workbook importer.';
 END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.guard_deleted_academic_import() FROM PUBLIC,anon,authenticated;
DO $$ DECLARE t text; BEGIN
 FOREACH t IN ARRAY ARRAY['students','categories','student_fee_assignments'] LOOP
  EXECUTE format('DROP TRIGGER IF EXISTS guard_deleted_academic_import ON public.%I',t);
  EXECUTE format('CREATE TRIGGER guard_deleted_academic_import BEFORE INSERT ON public.%I FOR EACH ROW EXECUTE FUNCTION public.guard_deleted_academic_import()',t);
 END LOOP;
END $$;

-- Snapshot only rows touched by a payload. Helpers cannot be called by clients.
CREATE OR REPLACE FUNCTION public.academic_import_snapshot(p_school uuid,p_payload jsonb)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,pg_temp AS $$
 SELECT jsonb_build_object(
 'students',coalesce((SELECT jsonb_agg(to_jsonb(s)) FROM public.students s WHERE s.school_id=p_school
   AND EXISTS(SELECT 1 FROM jsonb_array_elements(p_payload->'Students') r WHERE r->>'student_code'=s.admission_number)),'[]'::jsonb),
 'categories',coalesce((SELECT jsonb_agg(to_jsonb(c)) FROM public.categories c WHERE c.school_id=p_school
   AND EXISTS(SELECT 1 FROM jsonb_array_elements(p_payload->'Fee_Assessments') r WHERE lower(r->>'fee_head')=lower(c.name))),'[]'::jsonb),
 'student_fee_assignments',coalesce((SELECT jsonb_agg(to_jsonb(a)) FROM public.student_fee_assignments a
   JOIN public.categories c ON c.id=a.fee_category_id WHERE a.school_id=p_school
   AND EXISTS(SELECT 1 FROM jsonb_array_elements(p_payload->'Fee_Assessments') r
     WHERE r->>'student_code'=a.student_id AND r->>'academic_year'=a.academic_year AND lower(r->>'fee_head')=lower(c.name))),'[]'::jsonb));
$$;
REVOKE ALL ON FUNCTION public.academic_import_snapshot(uuid,jsonb) FROM PUBLIC,anon,authenticated;

DO $$ DECLARE definition text; BEGIN
 IF to_regprocedure('public.import_academic_workbook_core(uuid,text,jsonb)') IS NULL THEN
  ALTER FUNCTION public.import_academic_workbook(uuid,text,jsonb) RENAME TO import_academic_workbook_core;
 ELSIF to_regprocedure('public.import_academic_workbook(uuid,text,jsonb)') IS NOT NULL THEN
  -- Migration 12 may have been reapplied. Keep only the tagged public overload;
  -- its defaults also support legacy three-argument callers.
  DROP FUNCTION public.import_academic_workbook(uuid,text,jsonb);
 END IF;
 SELECT pg_get_functiondef('public.import_academic_workbook_core(uuid,text,jsonb)'::regprocedure) INTO definition;
 definition:=replace(definition,'WHERE school_id=v_school AND fingerprint=v_fingerprint;',
   'WHERE school_id=v_school AND fingerprint=v_fingerprint AND deleted_at IS NULL;');
 IF position('fingerprint=v_fingerprint AND deleted_at IS NULL' IN definition)=0 THEN
  RAISE EXCEPTION 'Unexpected migration 12 importer definition; install the current migration 12 before migration 13'; END IF;
 EXECUTE definition;
END $$;
REVOKE ALL ON FUNCTION public.import_academic_workbook_core(uuid,text,jsonb) FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION public.import_academic_workbook(
 p_school_id uuid,p_filename text,p_payload jsonb,p_tag_prefix text DEFAULT 'Import',p_tag_date date DEFAULT CURRENT_DATE)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE v_before jsonb; v_after jsonb; v_result jsonb; v_batch uuid; v_entity text; v_tag text; v_previous_setting text;
BEGIN
 IF auth.uid() IS NULL OR p_school_id IS DISTINCT FROM public.ledger_school_id() OR NOT public.has_ledger_access()
    OR NOT(public.is_ledger_accountant() OR public.is_ledger_admin()) THEN RAISE EXCEPTION 'Not authorized to import for this school'; END IF;
 IF p_tag_prefix IS NULL OR length(btrim(p_tag_prefix)) NOT BETWEEN 1 AND 80 OR p_tag_prefix ~ '[[:cntrl:]]' OR p_tag_date IS NULL THEN
  RAISE EXCEPTION 'Enter an import tag prefix (1–80 characters) and date'; END IF;
 v_tag:=btrim(p_tag_prefix)||'-'||to_char(p_tag_date,'YYYY-MM-DD');
 PERFORM pg_advisory_xact_lock(hashtextextended(p_school_id::text,0));
 v_before:=public.academic_import_snapshot(p_school_id,p_payload);
 v_previous_setting:=current_setting('ledger.academic_import_write',true);
 PERFORM set_config('ledger.academic_import_write','on',true);
 v_result:=public.import_academic_workbook_core(p_school_id,p_filename,p_payload);
 PERFORM set_config('ledger.academic_import_write',coalesce(v_previous_setting,''),true);
 v_batch:=(v_result->>'id')::uuid;
 IF NOT (v_result->>'already_imported')::boolean THEN
  v_after:=public.academic_import_snapshot(p_school_id,p_payload);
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

CREATE OR REPLACE FUNCTION public.list_academic_imports(p_school_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
BEGIN
 IF auth.uid() IS NULL OR p_school_id IS DISTINCT FROM public.ledger_school_id() OR NOT public.has_ledger_access() THEN RAISE EXCEPTION 'Not authorized for this school'; END IF;
 RETURN coalesce((SELECT jsonb_agg(row_to_json(r) ORDER BY r.created_at DESC,r.id) FROM (
  SELECT b.id,b.import_tag,b.filename,b.created_at,b.cleanup_supported,
   (SELECT count(*) FROM public.academic_enrollments e WHERE e.batch_id=b.id) enrollments,
   (SELECT count(*) FROM public.academic_import_assessments a WHERE a.batch_id=b.id) assessments,
   (SELECT count(*) FROM public.academic_historical_payments p WHERE p.batch_id=b.id) payments,
   (SELECT count(*) FROM public.academic_import_changes c WHERE c.batch_id=b.id AND c.entity='students' AND c.before_row IS NULL) new_students
  FROM public.academic_import_batches b WHERE b.school_id=p_school_id AND b.deleted_at IS NULL
 ) r),'[]'::jsonb);
END $$;
REVOKE ALL ON FUNCTION public.list_academic_imports(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.list_academic_imports(uuid) TO authenticated;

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
