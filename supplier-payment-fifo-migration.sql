-- Supplier payment FIFO allocation
-- Run once in Supabase SQL Editor.
-- Existing supplier payments remain unallocated (allocated_amount = 0), so
-- their historical effect on supplier balances is preserved.

ALTER TABLE public.payments
  ADD COLUMN IF NOT EXISTS allocated_amount numeric NOT NULL DEFAULT 0;

ALTER TABLE public.payments
  DROP CONSTRAINT IF EXISTS payments_allocated_amount_nonnegative;

ALTER TABLE public.payments
  ADD CONSTRAINT payments_allocated_amount_nonnegative
  CHECK (allocated_amount >= 0 AND allocated_amount <= amount);

CREATE OR REPLACE FUNCTION public.dms_record_payment(
  p_party_type text,
  p_amount numeric,
  p_payment_mode text,
  p_retailer_id uuid DEFAULT NULL::uuid,
  p_supplier_id uuid DEFAULT NULL::uuid,
  p_reference_number text DEFAULT NULL::text,
  p_payment_date date DEFAULT CURRENT_DATE,
  p_client_transaction_id text DEFAULT NULL::text
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_payment_id uuid;
  v_payment_no text;
  v_purchase record;
  v_remaining numeric(14,2);
  v_outstanding numeric(14,2);
  v_apply numeric(14,2);
  v_allocated numeric(14,2) := 0;
  v_new_paid numeric(14,2);
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  IF p_client_transaction_id IS NOT NULL AND btrim(p_client_transaction_id) <> '' THEN
    PERFORM pg_advisory_xact_lock(hashtextextended(p_client_transaction_id, 0));
    SELECT id INTO v_payment_id
    FROM public.payments
    WHERE client_transaction_id = p_client_transaction_id;

    IF v_payment_id IS NOT NULL THEN
      RETURN v_payment_id;
    END IF;
  END IF;

  IF p_amount IS NULL OR p_amount <= 0 THEN
    RAISE EXCEPTION 'Payment amount must be positive';
  END IF;

  IF p_party_type = 'retailer' THEN
    IF p_retailer_id IS NULL OR p_supplier_id IS NOT NULL
       OR NOT EXISTS (SELECT 1 FROM public.retailers WHERE id = p_retailer_id) THEN
      RAISE EXCEPTION 'Select a valid retailer';
    END IF;
  ELSIF p_party_type = 'supplier' THEN
    IF p_supplier_id IS NULL OR p_retailer_id IS NOT NULL
       OR NOT EXISTS (SELECT 1 FROM public.suppliers WHERE id = p_supplier_id) THEN
      RAISE EXCEPTION 'Select a valid supplier';
    END IF;
  ELSE
    RAISE EXCEPTION 'Invalid party type';
  END IF;

  IF p_payment_mode NOT IN ('Cash', 'UPI', 'Bank transfer', 'Cheque') THEN
    RAISE EXCEPTION 'Invalid payment mode';
  END IF;

  v_payment_no := 'PAY-' || to_char(clock_timestamp(), 'YYYYMMDD-HH24MISSMS');

  INSERT INTO public.payments (
    payment_number, party_type, retailer_id, supplier_id, amount,
    payment_mode, reference_number, payment_date, created_by,
    client_transaction_id, allocated_amount
  )
  VALUES (
    v_payment_no, p_party_type, p_retailer_id, p_supplier_id, p_amount,
    p_payment_mode, p_reference_number, p_payment_date, auth.uid(),
    NULLIF(btrim(p_client_transaction_id), ''), 0
  )
  RETURNING id INTO v_payment_id;

  -- Apply supplier payments to the oldest outstanding purchases first.
  -- Any excess remains unallocated and continues reducing the supplier's
  -- overall payable balance, as it did before this change.
  IF p_party_type = 'supplier' THEN
    v_remaining := round(p_amount, 2);

    FOR v_purchase IN
      SELECT id, total_amount, amount_paid
      FROM public.purchases
      WHERE supplier_id = p_supplier_id
        AND COALESCE(total_amount, 0) > COALESCE(amount_paid, 0) + 0.009
      ORDER BY purchase_date ASC, created_at ASC, id ASC
      FOR UPDATE
    LOOP
      EXIT WHEN v_remaining <= 0.009;

      v_outstanding := greatest(
        0,
        round(COALESCE(v_purchase.total_amount, 0) - COALESCE(v_purchase.amount_paid, 0), 2)
      );
      v_apply := least(v_remaining, v_outstanding);

      IF v_apply > 0 THEN
        v_new_paid := round(COALESCE(v_purchase.amount_paid, 0) + v_apply, 2);

        UPDATE public.purchases
        SET amount_paid = v_new_paid,
            payment_status = CASE
              WHEN v_new_paid >= COALESCE(total_amount, 0) - 0.009 THEN 'Completed'
              ELSE 'Partially paid'
            END,
            due_date = CASE
              WHEN v_new_paid >= COALESCE(total_amount, 0) - 0.009 THEN NULL
              ELSE due_date
            END,
            updated_at = now()
        WHERE id = v_purchase.id;

        v_remaining := round(v_remaining - v_apply, 2);
        v_allocated := round(v_allocated + v_apply, 2);
      END IF;
    END LOOP;

    UPDATE public.payments
    SET allocated_amount = v_allocated
    WHERE id = v_payment_id;
  END IF;

  INSERT INTO public.activity_logs(user_id, action, details)
  VALUES (
    auth.uid(),
    'payment_recorded',
    jsonb_build_object(
      'payment_id', v_payment_id,
      'payment_number', v_payment_no,
      'amount', p_amount,
      'party_type', p_party_type,
      'allocated_to_purchases', v_allocated
    )
  );

  RETURN v_payment_id;
END;
$function$;
