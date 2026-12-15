-- Apply after migrations 01–11. Standard workbook imports are additive and atomic.
BEGIN;
CREATE TABLE IF NOT EXISTS public.academic_import_batches (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), school_id uuid NOT NULL REFERENCES public.schools(id),
 fingerprint text NOT NULL, filename text NOT NULL, payload jsonb NOT NULL,
 created_by uuid NOT NULL, created_at timestamptz NOT NULL DEFAULT now(),
 UNIQUE(school_id, fingerprint)
);
CREATE TABLE IF NOT EXISTS public.academic_enrollments (
 school_id uuid NOT NULL REFERENCES public.schools(id), student_code text NOT NULL,
 academic_year text NOT NULL CHECK (academic_year ~ '^[0-9]{4}-[0-9]{2}$'),
 details jsonb NOT NULL, batch_id uuid NOT NULL REFERENCES public.academic_import_batches(id),
 PRIMARY KEY(school_id, student_code, academic_year)
);
CREATE TABLE IF NOT EXISTS public.academic_import_assessments (
 school_id uuid NOT NULL REFERENCES public.schools(id), student_code text NOT NULL,
 academic_year text NOT NULL, fee_head text NOT NULL, details jsonb NOT NULL,
 batch_id uuid NOT NULL REFERENCES public.academic_import_batches(id),
 PRIMARY KEY(school_id, student_code, academic_year, fee_head)
);
CREATE TABLE IF NOT EXISTS public.academic_historical_payments (
 school_id uuid NOT NULL REFERENCES public.schools(id), payment_key text NOT NULL,
 student_code text NOT NULL, academic_year text NOT NULL, fee_head text NOT NULL,
 amount numeric NOT NULL CHECK(amount > 0), term text, receipt_number text,
 payment_date date, payment_method text, remarks text,
 batch_id uuid NOT NULL REFERENCES public.academic_import_batches(id),
 PRIMARY KEY(school_id, payment_key)
);
DO $$ DECLARE t text; BEGIN
 FOREACH t IN ARRAY ARRAY['academic_import_batches','academic_enrollments','academic_import_assessments','academic_historical_payments'] LOOP
  EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
  EXECUTE format('DROP POLICY IF EXISTS academic_import_read ON public.%I', t);
  EXECUTE format('CREATE POLICY academic_import_read ON public.%I FOR SELECT TO authenticated USING (school_id = public.ledger_school_id() AND public.has_ledger_access())', t);
  EXECUTE format('REVOKE ALL ON public.%I FROM PUBLIC, anon, authenticated', t);
  EXECUTE format('GRANT SELECT ON public.%I TO authenticated', t);
 END LOOP;
END $$;

CREATE OR REPLACE FUNCTION public.import_academic_workbook(p_school_id uuid, p_filename text, p_payload jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
 v_school uuid := public.ledger_school_id(); v_batch uuid; v_existing jsonb;
 v_fingerprint text; r jsonb; v_parent integer; v_cat integer; v_student uuid;
 v_assigned numeric; v_discount numeric; v_gross numeric; v_agreed numeric;
BEGIN
 IF auth.uid() IS NULL OR p_school_id IS DISTINCT FROM v_school OR NOT public.has_ledger_access()
    OR NOT (public.is_ledger_accountant() OR public.is_ledger_admin()) THEN
  RAISE EXCEPTION 'Not authorized to import for this school';
 END IF;
 IF (p_payload->>'format_version') IS DISTINCT FROM '1'
    OR jsonb_typeof(p_payload->'Students') IS DISTINCT FROM 'array'
    OR jsonb_typeof(p_payload->'Fee_Assessments') IS DISTINCT FROM 'array'
    OR jsonb_typeof(p_payload->'Payments') IS DISTINCT FROM 'array' THEN
  RAISE EXCEPTION 'Invalid standard import payload';
 END IF;
 IF jsonb_array_length(p_payload->'Students') = 0 OR octet_length(p_payload::text) > 20000000 THEN
  RAISE EXCEPTION 'Empty or oversized workbook';
 END IF;
 -- Serialize imports per school, including differently packaged copies.
 PERFORM pg_advisory_xact_lock(hashtextextended(v_school::text, 0));
 v_fingerprint := md5(p_payload::text);
 SELECT id INTO v_batch FROM public.academic_import_batches WHERE school_id=v_school AND fingerprint=v_fingerprint;
 IF FOUND THEN RETURN jsonb_build_object('id',v_batch,'already_imported',true); END IF;
 INSERT INTO public.academic_import_batches(school_id,fingerprint,filename,payload,created_by)
 VALUES(v_school,v_fingerprint,p_filename,p_payload,auth.uid()) RETURNING id INTO v_batch;
 FOR r IN SELECT value FROM jsonb_array_elements(p_payload->'Students') LOOP
  IF nullif(btrim(r->>'student_code'),'') IS NULL OR nullif(btrim(r->>'student_name'),'') IS NULL
     OR nullif(btrim(r->>'class'),'') IS NULL OR coalesce(r->>'status','') NOT IN ('active','inactive') THEN
   RAISE EXCEPTION 'Student code, name, class and valid status are required';
  END IF;
  IF coalesce(r->>'academic_year','') !~ '^[0-9]{4}-[0-9]{2}$'
     OR right(r->>'academic_year',2)::integer <> (left(r->>'academic_year',4)::integer + 1) % 100 THEN
   RAISE EXCEPTION 'Invalid academic year';
  END IF;
  SELECT details INTO v_existing FROM public.academic_enrollments WHERE school_id=v_school AND student_code=r->>'student_code' AND academic_year=r->>'academic_year';
  IF FOUND AND v_existing <> r THEN RAISE EXCEPTION 'Conflicting existing enrollment: %',r->>'student_code'; END IF;
  SELECT id INTO v_student FROM public.students WHERE school_id=v_school AND admission_number=r->>'student_code';
  IF FOUND THEN
   IF EXISTS(SELECT 1 FROM public.students WHERE id=v_student AND lower(regexp_replace(btrim(name),'\s+',' ','g')) <> lower(regexp_replace(btrim(r->>'student_name'),'\s+',' ','g'))) THEN
    RAISE EXCEPTION 'Student code belongs to a different name: %',r->>'student_code';
   END IF;
  ELSE
   INSERT INTO public.students(school_id,admission_number,name,class,section,roll_number,father_name,phone,status)
   VALUES(v_school,r->>'student_code',r->>'student_name',r->>'class',r->>'section',r->>'roll_number',r->>'parent_name',r->>'phone',r->>'status') RETURNING id INTO v_student;
  END IF;
  -- Only directory records already managed by this importer follow their newest enrollment.
  IF EXISTS(SELECT 1 FROM public.academic_enrollments WHERE school_id=v_school AND student_code=r->>'student_code')
     AND NOT EXISTS(SELECT 1 FROM public.academic_enrollments WHERE school_id=v_school AND student_code=r->>'student_code' AND academic_year > r->>'academic_year') THEN
   UPDATE public.students SET class=r->>'class', section=r->>'section', roll_number=r->>'roll_number', status=r->>'status' WHERE id=v_student;
  END IF;
  INSERT INTO public.academic_enrollments VALUES(v_school,r->>'student_code',r->>'academic_year',r,v_batch) ON CONFLICT DO NOTHING;
 END LOOP;
 SELECT id INTO v_parent FROM public.categories WHERE school_id=v_school AND lower(name)='fees' AND parent_id IS NULL LIMIT 1;
 IF v_parent IS NULL THEN RAISE EXCEPTION 'Fees parent category is missing'; END IF;
 FOR r IN SELECT value FROM jsonb_array_elements(p_payload->'Fee_Assessments') LOOP
  IF NOT EXISTS(SELECT 1 FROM public.academic_enrollments WHERE school_id=v_school AND student_code=r->>'student_code' AND academic_year=r->>'academic_year')
     OR nullif(btrim(r->>'fee_head'),'') IS NULL OR jsonb_typeof(r->'agreed_amount') IS DISTINCT FROM 'number' THEN
   RAISE EXCEPTION 'Invalid assessment or missing enrollment';
  END IF;
  v_agreed := (r->>'agreed_amount')::numeric;
  IF v_agreed < 0 THEN RAISE EXCEPTION 'Negative agreed fee'; END IF;
  v_gross := nullif(r->>'gross_amount','')::numeric; v_discount := nullif(r->>'discount_amount','')::numeric;
  -- Preserve the agreed fee, even when the source discount arithmetic is inconsistent.
  IF v_gross >= 0 AND v_discount >= 0 AND abs(v_gross-v_discount-v_agreed) <= .01 THEN
   v_assigned := v_gross;
  ELSE v_assigned := v_agreed; v_discount := 0; END IF;
  SELECT details INTO v_existing FROM public.academic_import_assessments WHERE school_id=v_school AND student_code=r->>'student_code' AND academic_year=r->>'academic_year' AND fee_head=lower(r->>'fee_head');
  IF FOUND AND v_existing <> r THEN RAISE EXCEPTION 'Conflicting existing assessment: %',r->>'student_code'; END IF;
  SELECT id INTO v_cat FROM public.categories WHERE school_id=v_school AND parent_id=v_parent AND lower(name)=lower(r->>'fee_head') LIMIT 1;
  IF v_cat IS NULL THEN
   INSERT INTO public.categories(school_id,name,parent_id,type,frequency) VALUES(v_school,r->>'fee_head',v_parent,'all','Yearly') RETURNING id INTO v_cat;
  END IF;
  IF EXISTS(SELECT 1 FROM public.student_fee_assignments WHERE school_id=v_school AND student_id=r->>'student_code' AND academic_year=r->>'academic_year' AND fee_category_id=v_cat
   AND (abs(assigned_amount-v_assigned)>.01 OR abs(coalesce(discount_amount,0)-coalesce(v_discount,0))>.01)) THEN
   RAISE EXCEPTION 'Existing fee assignment differs; review it before importing';
  END IF;
  IF NOT EXISTS(SELECT 1 FROM public.student_fee_assignments WHERE school_id=v_school AND student_id=r->>'student_code' AND academic_year=r->>'academic_year' AND fee_category_id=v_cat) THEN
   INSERT INTO public.student_fee_assignments(school_id,student_id,academic_year,fee_category_id,assigned_amount,discount_amount,remarks)
   VALUES(v_school,r->>'student_code',r->>'academic_year',v_cat,v_assigned,coalesce(v_discount,0),coalesce(r->>'remarks',''));
  END IF;
  INSERT INTO public.academic_import_assessments VALUES(v_school,r->>'student_code',r->>'academic_year',lower(r->>'fee_head'),r,v_batch) ON CONFLICT DO NOTHING;
 END LOOP;
 FOR r IN SELECT value FROM jsonb_array_elements(p_payload->'Payments') LOOP
  IF nullif(btrim(r->>'payment_key'),'') IS NULL OR jsonb_typeof(r->'amount') IS DISTINCT FROM 'number'
     OR (r->>'amount')::numeric <= 0 OR coalesce(r->>'term','') NOT IN ('','1','2','3')
     OR NOT EXISTS(SELECT 1 FROM public.academic_import_assessments WHERE school_id=v_school AND student_code=r->>'student_code' AND academic_year=r->>'academic_year' AND fee_head=lower(r->>'fee_head')) THEN
   RAISE EXCEPTION 'Invalid payment or missing assessment';
  END IF;
  IF nullif(r->>'payment_date','') IS NOT NULL AND (r->>'payment_date') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN RAISE EXCEPTION 'Use ISO payment dates'; END IF;
  SELECT jsonb_build_object('student_code',student_code,'academic_year',academic_year,'fee_head',fee_head,'amount',amount,'term',coalesce(term,''),'receipt_number',coalesce(receipt_number,''),'payment_date',coalesce(payment_date::text,''),'payment_method',coalesce(payment_method,''),'remarks',coalesce(remarks,''),'payment_key',payment_key)
   INTO v_existing FROM public.academic_historical_payments WHERE school_id=v_school AND payment_key=r->>'payment_key';
  IF FOUND THEN
   IF v_existing <> r THEN RAISE EXCEPTION 'Payment key has conflicting content: %',r->>'payment_key'; END IF;
   CONTINUE;
  END IF;
  -- Never silently double count a receipt that is already in either payment store.
  IF nullif(r->>'receipt_number','') IS NOT NULL AND (
   EXISTS(SELECT 1 FROM public.fee_payments WHERE school_id=v_school AND academic_year=r->>'academic_year' AND lower(fee_type)=lower(r->>'fee_head') AND lower(btrim(receipt_number))=lower(r->>'receipt_number') AND coalesce(status,'completed') NOT IN ('void','reversed')) OR
   EXISTS(SELECT 1 FROM public.transactions WHERE school_id=v_school AND type='income' AND main_category='Fees' AND coalesce(is_deleted,false)=false AND lower(sub_category)=lower(r->>'fee_head') AND lower(btrim(reference))=lower(r->>'receipt_number')) OR
   EXISTS(SELECT 1 FROM public.academic_historical_payments WHERE school_id=v_school AND academic_year=r->>'academic_year' AND lower(fee_head)=lower(r->>'fee_head') AND lower(btrim(receipt_number))=lower(r->>'receipt_number'))) THEN
   RAISE EXCEPTION 'Receipt already exists; resolve duplicate: %',r->>'receipt_number';
  END IF;
  INSERT INTO public.academic_historical_payments(school_id,payment_key,student_code,academic_year,fee_head,amount,term,receipt_number,payment_date,payment_method,remarks,batch_id)
   VALUES(v_school,r->>'payment_key',r->>'student_code',r->>'academic_year',r->>'fee_head',(r->>'amount')::numeric,r->>'term',r->>'receipt_number',nullif(r->>'payment_date','')::date,r->>'payment_method',r->>'remarks',v_batch);
 END LOOP;
 RETURN jsonb_build_object('id',v_batch,'already_imported',false);
END $$;
REVOKE ALL ON FUNCTION public.import_academic_workbook(uuid,text,jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.import_academic_workbook(uuid,text,jsonb) TO authenticated;
-- Preserve the migration-09 posting contract while including historical balances
-- in backend overpayment/receipt checks. Same school lock serializes with imports.
CREATE OR REPLACE FUNCTION public.record_student_fee_payment(
  p_student_id uuid,
  p_academic_year text,
  p_fee_assignment_id integer DEFAULT NULL,
  p_fee_category_id integer DEFAULT NULL,
  p_fee_month text DEFAULT '',
  p_payment_date date DEFAULT CURRENT_DATE,
  p_amount numeric DEFAULT NULL,
  p_payment_mode text DEFAULT 'cash',
  p_receipt_number text DEFAULT NULL,
  p_reference_number text DEFAULT NULL,
  p_remarks text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_user_id uuid;
  v_user_email text;
  v_user_name text;
  v_school_id uuid;
  v_student record;
  v_assign record;
  v_fee_type text;
  v_net_assigned numeric(14,2);
  v_already_paid numeric(14,2);
  v_prev_balance numeric(14,2);
  v_rem_balance numeric(14,2);
  v_normalized_mode text;
  v_receipt text;
  v_tx_id integer;
  v_payment_id uuid;
  v_particulars text;
  v_tx_json jsonb;
BEGIN
  v_user_id := auth.uid();
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'LEDGER_AUTH_REQUIRED: Please sign in to record fee payments.';
  END IF;

  IF NOT public.has_ledger_access() THEN
    RAISE EXCEPTION 'LEDGER_ACCESS_DENIED: Active Ledger access required.';
  END IF;

  IF NOT (public.is_ledger_accountant() OR public.is_ledger_admin()) THEN
    RAISE EXCEPTION 'LEDGER_PERMISSION_DENIED: Only authorized accountants or admins can record fee payments.';
  END IF;

  v_school_id := public.ledger_school_id();
  PERFORM pg_advisory_xact_lock(hashtextextended(v_school_id::text, 0));

  IF p_amount IS NULL OR p_amount <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: Payment amount must be greater than zero.';
  END IF;

  v_receipt := btrim(COALESCE(p_receipt_number, ''));
  IF v_receipt = '' THEN
    RAISE EXCEPTION 'RECEIPT_REQUIRED: Receipt number is required.';
  END IF;

  IF p_academic_year IS NULL OR btrim(p_academic_year) = '' THEN
    RAISE EXCEPTION 'ACADEMIC_YEAR_REQUIRED: Academic year is required.';
  END IF;

  IF EXISTS (SELECT 1 FROM public.academic_historical_payments
    WHERE school_id = v_school_id AND lower(btrim(receipt_number)) = lower(v_receipt)) THEN
    RAISE EXCEPTION 'DUPLICATE_RECEIPT: Historical receipt already exists: %', v_receipt;
  END IF;

  -- Check unique receipt number
  IF EXISTS (
    SELECT 1 FROM public.fee_payments
    WHERE school_id = v_school_id
      AND lower(btrim(receipt_number)) = lower(v_receipt)
      AND status = 'completed'
  ) OR EXISTS (
    SELECT 1 FROM public.transactions
    WHERE school_id = v_school_id
      AND is_deleted = false
      AND type = 'income'
      AND main_category = 'Fees'
      AND lower(btrim(COALESCE(reference, ''))) = lower(v_receipt)
  ) THEN
    RAISE EXCEPTION 'DUPLICATE_RECEIPT: Receipt number "%" already exists.', v_receipt;
  END IF;

  -- Lookup & validate student
  SELECT id, admission_number, name, class, section, status, school_id
  INTO v_student
  FROM public.students
  WHERE id = p_student_id;

  IF v_student.id IS NULL THEN
    RAISE EXCEPTION 'STUDENT_NOT_FOUND: Selected student record does not exist.';
  END IF;

  IF v_student.school_id <> v_school_id THEN
    RAISE EXCEPTION 'STUDENT_SCHOOL_MISMATCH: Student belongs to a different school.';
  END IF;

  IF v_student.status <> 'active' THEN
    RAISE EXCEPTION 'INACTIVE_STUDENT: Cannot collect fees for inactive student % (%).', v_student.name, v_student.admission_number;
  END IF;

  -- Resolve & lock assignment
  IF p_fee_assignment_id IS NOT NULL THEN
    SELECT *
    INTO v_assign
    FROM public.student_fee_assignments
    WHERE id = p_fee_assignment_id
      AND school_id = v_school_id
    FOR UPDATE;
  ELSE
    SELECT *
    INTO v_assign
    FROM public.student_fee_assignments
    WHERE school_id = v_school_id
      AND (student_uuid = p_student_id OR student_id = v_student.admission_number)
      AND academic_year = p_academic_year
      AND fee_category_id = p_fee_category_id
    FOR UPDATE;
  END IF;

  IF v_assign.id IS NULL THEN
    RAISE EXCEPTION 'FEE_ASSIGNMENT_NOT_FOUND: Student has no fee assignment for the selected fee head and academic year.';
  END IF;

  IF (v_assign.student_uuid IS NOT NULL AND v_assign.student_uuid <> p_student_id)
     OR (v_assign.student_uuid IS NULL AND v_assign.student_id <> v_student.admission_number) THEN
    RAISE EXCEPTION 'FEE_ASSIGNMENT_MISMATCH: Fee assignment does not belong to selected student.';
  END IF;

  SELECT name INTO v_fee_type
  FROM public.categories
  WHERE id = v_assign.fee_category_id;

  IF v_fee_type IS NULL THEN
    RAISE EXCEPTION 'FEE_CATEGORY_NOT_FOUND: Fee category does not exist.';
  END IF;

  v_net_assigned := GREATEST(0, COALESCE(v_assign.assigned_amount, 0) - COALESCE(v_assign.discount_amount, 0));

  SELECT COALESCE(SUM(fp.amount), 0)
  INTO v_already_paid
  FROM public.fee_payments fp
  JOIN public.transactions t ON t.id = fp.transaction_id
  WHERE fp.school_id = v_school_id
    AND (fp.fee_assignment_id = v_assign.id OR (
      fp.student_admission_number = v_student.admission_number
      AND fp.academic_year = v_assign.academic_year
      AND fp.fee_category_id = v_assign.fee_category_id
    ))
    AND fp.status = 'completed'
    AND t.is_deleted = false;

  SELECT v_already_paid + COALESCE(SUM(amount), 0) INTO v_already_paid
  FROM public.academic_historical_payments
  WHERE school_id = v_school_id AND student_code = v_student.admission_number
    AND academic_year = v_assign.academic_year AND lower(fee_head) = lower(v_fee_type);

  v_prev_balance := GREATEST(0, v_net_assigned - v_already_paid);

  IF p_amount > v_prev_balance THEN
    RAISE EXCEPTION 'OVERPAYMENT_REJECTED: Payment ₹% exceeds outstanding balance ₹% for %.', p_amount, v_prev_balance, v_fee_type;
  END IF;

  v_rem_balance := v_prev_balance - p_amount;

  -- Normalize payment mode
  v_normalized_mode := lower(trim(COALESCE(p_payment_mode, 'cash')));
  IF v_normalized_mode IN ('bank', 'bank_transfer', 'bank transfer', 'neft', 'rtgs', 'imps') THEN
    v_normalized_mode := 'bank_transfer';
  ELSIF v_normalized_mode IN ('cheque', 'check') THEN
    v_normalized_mode := 'cheque';
  ELSIF v_normalized_mode IN ('upi', 'qr') THEN
    v_normalized_mode := 'upi';
  ELSIF v_normalized_mode = 'cash' THEN
    v_normalized_mode := 'cash';
  ELSE
    v_normalized_mode := 'other';
  END IF;

  SELECT u.email, COALESCE(up.full_name, u.email)
  INTO v_user_email, v_user_name
  FROM public.users u
  LEFT JOIN public.user_profiles up ON up.email = u.email
  WHERE u.id = v_user_id;

  v_user_email := COALESCE(v_user_email, v_user_id::text);
  v_user_name := COALESCE(v_user_name, v_user_email);

  v_particulars := v_fee_type || ' Fee - ' || v_student.name || ' (' || v_student.admission_number || ')';
  IF COALESCE(btrim(p_fee_month), '') <> '' THEN
    v_particulars := v_particulars || ' [' || btrim(p_fee_month) || ']';
  END IF;
  IF COALESCE(btrim(p_remarks), '') <> '' THEN
    v_particulars := v_particulars || ' - ' || btrim(p_remarks);
  END IF;

  SELECT COALESCE(
    CASE
      WHEN pg_get_serial_sequence('public.transactions', 'id') IS NOT NULL
      THEN nextval(pg_get_serial_sequence('public.transactions', 'id'))
      ELSE (SELECT COALESCE(MAX(id), 0) + 1 FROM public.transactions)
    END,
    1
  ) INTO v_tx_id;

  INSERT INTO public.transactions (
    id, school_id, type, date, reference, particulars, amount, head,
    main_category, sub_category, tags, bank_amount, cheque_count,
    student_id, payment_mode, user_id, created_by, updated_by, is_deleted
  ) VALUES (
    v_tx_id,
    v_school_id,
    'income',
    COALESCE(p_payment_date, CURRENT_DATE),
    v_receipt,
    v_particulars,
    p_amount,
    'Fees',
    'Fees',
    v_fee_type,
    ARRAY[v_normalized_mode],
    CASE WHEN v_normalized_mode IN ('bank_transfer', 'upi', 'cheque') THEN p_amount ELSE 0 END,
    CASE WHEN v_normalized_mode = 'cheque' THEN 1 ELSE 0 END,
    p_student_id,
    v_normalized_mode,
    v_user_id,
    v_user_email,
    v_user_email,
    false
  );

  INSERT INTO public.fee_payments (
    id, transaction_id, school_id, student_id, student_admission_number,
    fee_assignment_id, fee_category_id, academic_year, fee_month, fee_type,
    amount, payment_date, payment_mode, receipt_number, reference_number,
    remarks, status, created_by, updated_by
  ) VALUES (
    gen_random_uuid(),
    v_tx_id,
    v_school_id,
    p_student_id,
    v_student.admission_number,
    v_assign.id,
    v_assign.fee_category_id,
    v_assign.academic_year,
    COALESCE(btrim(p_fee_month), ''),
    v_fee_type,
    p_amount,
    COALESCE(p_payment_date, CURRENT_DATE),
    v_normalized_mode,
    v_receipt,
    NULLIF(btrim(COALESCE(p_reference_number, '')), ''),
    NULLIF(btrim(COALESCE(p_remarks, '')), ''),
    'completed',
    v_user_id,
    v_user_id
  )
  RETURNING id INTO v_payment_id;

  v_tx_json := jsonb_build_object(
    'id', v_tx_id,
    'type', 'income',
    'date', COALESCE(p_payment_date, CURRENT_DATE),
    'reference', v_receipt,
    'particulars', v_particulars,
    'amount', p_amount,
    'mainCategory', 'Fees',
    'subCategory', v_fee_type,
    'paymentMode', v_normalized_mode,
    'studentId', p_student_id,
    'admissionNumber', v_student.admission_number
  );

  INSERT INTO public.transaction_revisions (
    id, school_id, transaction_id, action, old_values, new_values, user_id, created_by
  ) VALUES (
    gen_random_uuid(), v_school_id, v_tx_id, 'CREATE', NULL, v_tx_json, v_user_id, v_user_email
  );

  INSERT INTO public.activity_history (
    id, school_id, date, time, user_name, user_email, user_id, auth_user_id,
    activity_type, transaction_id, description, device_status, sync_status
  ) VALUES (
    gen_random_uuid(),
    v_school_id,
    COALESCE(p_payment_date, CURRENT_DATE),
    to_char(clock_timestamp(), 'HH12:MI:SS AM'),
    v_user_name,
    v_user_email,
    v_user_id,
    v_user_id,
    'Collect Student Fee',
    v_tx_id,
    'Collected ₹' || p_amount::text || ' (' || v_fee_type || ') from ' || v_student.name || ' [' || v_student.admission_number || '], Receipt #' || v_receipt,
    'Online',
    'synced'
  );

  RETURN jsonb_build_object(
    'payment_id', v_payment_id,
    'transaction_id', v_tx_id,
    'student_id', p_student_id,
    'admission_number', v_student.admission_number,
    'fee_assignment_id', v_assign.id,
    'fee_category_id', v_assign.fee_category_id,
    'fee_type', v_fee_type,
    'academic_year', v_assign.academic_year,
    'fee_month', COALESCE(btrim(p_fee_month), ''),
    'payment_date', COALESCE(p_payment_date, CURRENT_DATE),
    'amount', p_amount,
    'payment_mode', v_normalized_mode,
    'receipt_number', v_receipt,
    'reference_number', NULLIF(btrim(COALESCE(p_reference_number, '')), ''),
    'remarks', NULLIF(btrim(COALESCE(p_remarks, '')), ''),
    'previous_balance', v_prev_balance,
    'remaining_balance', v_rem_balance,
    'created_by', v_user_email
  );
END;
$$;
REVOKE ALL ON FUNCTION public.record_student_fee_payment(uuid,text,integer,integer,text,date,numeric,text,text,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_student_fee_payment(uuid,text,integer,integer,text,date,numeric,text,text,text,text) TO authenticated;
COMMIT;
