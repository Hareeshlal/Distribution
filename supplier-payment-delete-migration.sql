-- Safe deletion and reversal history for FIFO supplier payment allocations.
-- Run this migration in Supabase SQL Editor after supplier-payment-fifo-migration.sql.

CREATE TABLE IF NOT EXISTS public.supplier_payment_allocations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  payment_id uuid NOT NULL REFERENCES public.payments(id) ON DELETE CASCADE,
  purchase_id uuid NOT NULL REFERENCES public.purchases(id) ON DELETE RESTRICT,
  allocated_amount numeric(14,2) NOT NULL CHECK (allocated_amount > 0),
  previous_amount_paid numeric(14,2) NOT NULL,
  previous_payment_status text,
  previous_due_date date,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS supplier_payment_allocations_payment_id_idx
  ON public.supplier_payment_allocations(payment_id);
CREATE INDEX IF NOT EXISTS supplier_payment_allocations_purchase_id_idx
  ON public.supplier_payment_allocations(purchase_id);

ALTER TABLE public.supplier_payment_allocations ENABLE ROW LEVEL SECURITY;

-- Only the SECURITY DEFINER payment RPCs access this internal ledger.
REVOKE ALL ON public.supplier_payment_allocations FROM anon, authenticated;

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
    IF v_payment_id IS NOT NULL THEN RETURN v_payment_id; END IF;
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

  -- Serialize payments for the same supplier so FIFO allocation is deterministic.
  IF p_party_type = 'supplier' THEN
    PERFORM pg_advisory_xact_lock(hashtextextended(p_supplier_id::text, 0));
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

  IF p_party_type = 'supplier' THEN
    v_remaining := round(p_amount, 2);

    FOR v_purchase IN
      SELECT id, total_amount, amount_paid, payment_status, due_date
      FROM public.purchases
      WHERE supplier_id = p_supplier_id
        AND COALESCE(total_amount, 0) > COALESCE(amount_paid, 0) + 0.009
      ORDER BY purchase_date ASC, created_at ASC, id ASC
      FOR UPDATE
    LOOP
      EXIT WHEN v_remaining <= 0.009;
      v_outstanding := greatest(0, round(COALESCE(v_purchase.total_amount, 0) - COALESCE(v_purchase.amount_paid, 0), 2));
      v_apply := least(v_remaining, v_outstanding);

      IF v_apply > 0 THEN
        v_new_paid := round(COALESCE(v_purchase.amount_paid, 0) + v_apply, 2);

        INSERT INTO public.supplier_payment_allocations (
          payment_id, purchase_id, allocated_amount,
          previous_amount_paid, previous_payment_status, previous_due_date
        )
        VALUES (
          v_payment_id, v_purchase.id, v_apply,
          COALESCE(v_purchase.amount_paid, 0), v_purchase.payment_status, v_purchase.due_date
        );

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

    UPDATE public.payments SET allocated_amount = v_allocated WHERE id = v_payment_id;
  END IF;

  INSERT INTO public.activity_logs(user_id, action, details)
  VALUES (
    auth.uid(), 'payment_recorded',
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

CREATE OR REPLACE FUNCTION public.dms_delete_supplier_payment(p_payment_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_payment public.payments%ROWTYPE;
  v_allocation record;
  v_restored_paid numeric(14,2);
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  SELECT * INTO v_payment
  FROM public.payments
  WHERE id = p_payment_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Payment not found';
  END IF;
  IF v_payment.party_type <> 'supplier' THEN
    RAISE EXCEPTION 'This action is only for supplier payments';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended(v_payment.supplier_id::text, 0));

  IF COALESCE(v_payment.allocated_amount, 0) > 0.009
     AND NOT EXISTS (
       SELECT 1 FROM public.supplier_payment_allocations
       WHERE payment_id = p_payment_id
     ) THEN
    RAISE EXCEPTION 'This payment was allocated before allocation history was enabled. It cannot be safely deleted yet.';
  END IF;

  FOR v_allocation IN
    SELECT a.*, p.total_amount, p.amount_paid
    FROM public.supplier_payment_allocations a
    JOIN public.purchases p ON p.id = a.purchase_id
    WHERE a.payment_id = p_payment_id
    ORDER BY a.created_at DESC, a.id DESC
    FOR UPDATE OF p
  LOOP
    v_restored_paid := greatest(
      0,
      round(COALESCE(v_allocation.amount_paid, 0) - v_allocation.allocated_amount, 2)
    );

    UPDATE public.purchases
    SET amount_paid = v_restored_paid,
        payment_status = CASE
          WHEN v_restored_paid <= 0.009 THEN 'Credit'
          WHEN v_restored_paid >= COALESCE(total_amount, 0) - 0.009 THEN 'Completed'
          ELSE 'Partially paid'
        END,
        due_date = CASE
          WHEN v_restored_paid >= COALESCE(total_amount, 0) - 0.009 THEN NULL
          ELSE v_allocation.previous_due_date
        END,
        updated_at = now()
    WHERE id = v_allocation.purchase_id;
  END LOOP;

  DELETE FROM public.payments WHERE id = p_payment_id;
END;
$function$;

GRANT EXECUTE ON FUNCTION public.dms_delete_supplier_payment(uuid) TO authenticated;
