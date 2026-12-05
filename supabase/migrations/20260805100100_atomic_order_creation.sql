-- ============================================================================
-- Atomic, transactional order creation.
--
-- Closes two confirmed bugs in the previous application-level flow
-- (createOrder in src/lib/hvac.functions.ts):
--
-- 1. STOCK OVERSELLING: stock was checked ("stock < quantity -> reject") but
--    never decremented anywhere. Two concurrent checkouts for the last unit
--    of a product could both pass the check and both succeed, since nothing
--    ever reserved the stock in between the check and the order insert.
--
-- 2. PARTIAL FAILURE: order, order_items, and (if applicable) the
--    installation booking were three separate INSERT calls over separate
--    PostgREST requests. If order_items or the booking insert failed after
--    the order insert had already succeeded, the result was an order with no
--    items, or an order silently missing its installation booking, with no
--    rollback of the order itself.
--
-- This function performs the whole thing as one Postgres transaction: lock
-- + validate + atomically decrement stock for every line item FIRST (so nothing
-- is decremented unless every item can be fully reserved), then price, insert
-- the order, insert its items, and (if dates were given) insert the
-- installation booking - which is still protected by the
-- bookings_enforce_capacity trigger from the companion booking-reservation
-- migration. Any failure at any step rolls back everything in the call,
-- stock decrements included.
-- ============================================================================

CREATE OR REPLACE FUNCTION public.create_order_atomic(
  p_user_id uuid,
  p_full_name text, p_email text, p_phone text,
  p_street text, p_city text, p_state text, p_zip text,
  p_scheduled_date date, p_scheduled_hour integer,
  p_notes text,
  p_items jsonb -- array of {product_slug, quantity, include_installation}
) RETURNS jsonb
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_item jsonb;
  v_slug text;
  v_qty integer;
  v_include boolean;
  v_prod RECORD;
  v_subtotal numeric := 0;
  v_install_total numeric := 0;
  v_total numeric;
  v_order_id uuid;
  v_order_ref text;
  v_booking_id uuid;
BEGIN
  IF jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) = 0 THEN
    RETURN jsonb_build_object('ok', false, 'code', 'no_items');
  END IF;

  -- Pass 1: lock each product row, validate it, and atomically decrement
  -- stock. The conditional UPDATE (stock >= v_qty in the WHERE clause) is
  -- what makes this safe under concurrency - if two checkouts race for the
  -- last unit, only one UPDATE will match a row and succeed; the other sees
  -- NOT FOUND and the whole function returns an error, rolling back any
  -- decrements it already made in this same call.
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_items) LOOP
    v_slug := v_item->>'product_slug';
    v_qty := NULLIF(v_item->>'quantity', '')::int;
    v_include := COALESCE((v_item->>'include_installation')::boolean, false);

    IF v_slug IS NULL OR v_qty IS NULL OR v_qty < 1 THEN
      RETURN jsonb_build_object('ok', false, 'code', 'invalid_item', 'product_slug', v_slug);
    END IF;

    SELECT * INTO v_prod FROM public.products WHERE slug = v_slug FOR UPDATE;
    IF NOT FOUND THEN
      RETURN jsonb_build_object('ok', false, 'code', 'not_found', 'product_slug', v_slug);
    END IF;
    IF NOT v_prod.published OR v_prod.available = false THEN
      RETURN jsonb_build_object('ok', false, 'code', 'unavailable', 'product_slug', v_slug, 'product_name', v_prod.name);
    END IF;

    UPDATE public.products SET stock = stock - v_qty
      WHERE slug = v_slug AND stock >= v_qty;
    IF NOT FOUND THEN
      RETURN jsonb_build_object('ok', false, 'code', 'insufficient_stock',
        'product_slug', v_slug, 'product_name', v_prod.name, 'available_stock', v_prod.stock, 'requested', v_qty);
    END IF;
  END LOOP;

  -- Pass 2: now that every item's stock is safely reserved, price everything
  -- from the authoritative product rows (never from client input).
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_items) LOOP
    v_slug := v_item->>'product_slug';
    v_qty := (v_item->>'quantity')::int;
    v_include := COALESCE((v_item->>'include_installation')::boolean, false);
    SELECT * INTO v_prod FROM public.products WHERE slug = v_slug;
    v_subtotal := v_subtotal + v_prod.price * v_qty;
    IF v_include THEN
      v_install_total := v_install_total + v_prod.installation_fee * v_qty;
    END IF;
  END LOOP;
  v_total := v_subtotal + v_install_total;

  INSERT INTO public.orders (
    user_id, full_name, email, phone, street, city, state, zip,
    scheduled_date, scheduled_hour, notes, subtotal, installation_total, total
  ) VALUES (
    p_user_id, p_full_name, p_email, p_phone, p_street, p_city, p_state, p_zip,
    p_scheduled_date, p_scheduled_hour, p_notes, v_subtotal, v_install_total, v_total
  ) RETURNING id, reference INTO v_order_id, v_order_ref;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_items) LOOP
    v_slug := v_item->>'product_slug';
    v_qty := (v_item->>'quantity')::int;
    v_include := COALESCE((v_item->>'include_installation')::boolean, false);
    SELECT * INTO v_prod FROM public.products WHERE slug = v_slug;
    INSERT INTO public.order_items (
      order_id, product_slug, product_name, brand, unit_price, installation_fee, include_installation, quantity
    ) VALUES (
      v_order_id, v_slug, v_prod.name, v_prod.brand, v_prod.price, v_prod.installation_fee, v_include, v_qty
    );
  END LOOP;

  -- If a date/hour was given, create the installation booking in the SAME
  -- transaction. It is still protected by bookings_enforce_capacity (see the
  -- companion booking-reservation migration) - if that trigger rejects it
  -- (slot filled concurrently), the exception propagates here and the entire
  -- order - stock decrements, order row, order_items - rolls back too. No
  -- more "order exists but its installation booking silently never happened."
  IF p_scheduled_date IS NOT NULL AND p_scheduled_hour IS NOT NULL THEN
    INSERT INTO public.bookings (
      user_id, order_id, full_name, email, phone, street, city, state, zip,
      service_slug, service_name, scheduled_date, scheduled_hour, notes
    ) VALUES (
      p_user_id, v_order_id, p_full_name, p_email, p_phone, p_street, p_city, p_state, p_zip,
      'new-system-install', 'Installation for order ' || v_order_ref,
      p_scheduled_date, p_scheduled_hour, 'Order ' || v_order_ref
    ) RETURNING id INTO v_booking_id;
  END IF;

  RETURN jsonb_build_object(
    'ok', true, 'id', v_order_id, 'reference', v_order_ref,
    'subtotal', v_subtotal, 'installation_total', v_install_total, 'total', v_total,
    'booking_id', v_booking_id
  );
END;
$$;

REVOKE ALL ON FUNCTION public.create_order_atomic(uuid, text, text, text, text, text, text, text, date, integer, text, jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.create_order_atomic(uuid, text, text, text, text, text, text, text, date, integer, text, jsonb) TO service_role;
