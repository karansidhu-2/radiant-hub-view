-- ============================================================================
-- Shared, atomic booking reservation — single source of truth for capacity,
-- business hours, and slot locking across the website, installation checkout,
-- MCP booking tool, and admin reschedule.
--
-- STATUS: this file was found drafted at
-- drizzle/migrations/0000_shared_booking_reservation.sql — a location
-- Supabase's own migration tooling never applies. It was never run against
-- the live database. This copy places it correctly in supabase/migrations/,
-- after a light review and ordering check against the current migration
-- history (latest prior: 20260805095226), but it has NOT yet been executed
-- against the live project. Apply via the Supabase SQL Editor for project
-- fwdysvinyusuijplooex (or `supabase db push` if you use the CLI locally)
-- BEFORE merging the companion app-code branch that calls reserve_booking(),
-- since that RPC must exist before the new client code can call it, and the
-- old client-side INSERT path stops working the moment this migration runs
-- (see the REVOKE at the bottom).
-- ============================================================================

ALTER TABLE public.site_settings
  ADD COLUMN IF NOT EXISTS booking_timezone text NOT NULL DEFAULT 'America/New_York',
  ADD COLUMN IF NOT EXISTS booking_first_hour integer NOT NULL DEFAULT 8,
  ADD COLUMN IF NOT EXISTS booking_last_hour integer NOT NULL DEFAULT 17,
  ADD COLUMN IF NOT EXISTS booking_days integer[] NOT NULL DEFAULT '{1,2,3,4,5,6}',
  ADD COLUMN IF NOT EXISTS booking_min_lead_minutes integer NOT NULL DEFAULT 60,
  ADD COLUMN IF NOT EXISTS booking_max_days_ahead integer NOT NULL DEFAULT 180;

ALTER TABLE public.site_settings
  ADD CONSTRAINT site_settings_booking_hours_chk
    CHECK (booking_first_hour BETWEEN 0 AND 23 AND booking_last_hour BETWEEN booking_first_hour AND 23),
  ADD CONSTRAINT site_settings_booking_lead_chk
    CHECK (booking_min_lead_minutes >= 0 AND booking_max_days_ahead BETWEEN 1 AND 730);

-- Single source of truth for whether a slot can take one more booking.
CREATE OR REPLACE FUNCTION public.booking_slot_status(
  _date date, _hour integer, _service_slug text,
  _exclude_booking uuid DEFAULT NULL, _check_rules boolean DEFAULT true
) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  s public.site_settings%ROWTYPE;
  v_skill text;
  v_svc_found boolean := false;
  v_techs integer;
  v_qualified integer;
  v_pool integer;
  v_skill_cap integer;
  v_total integer;
  v_skill_load integer := 0;
  v_tz text;
  v_start timestamptz;
BEGIN
  SELECT * INTO s FROM public.site_settings WHERE singleton = true LIMIT 1;
  v_tz := COALESCE(s.booking_timezone, 'America/New_York');

  IF _service_slug IS NOT NULL THEN
    SELECT NULLIF(btrim(required_skill), ''), true INTO v_skill, v_svc_found
      FROM public.services WHERE slug = _service_slug AND (published OR NOT _check_rules);
  END IF;

  IF _check_rules THEN
    IF _date IS NULL OR _hour IS NULL THEN
      RETURN jsonb_build_object('ok', false, 'code', 'invalid_time');
    END IF;
    IF _service_slug IS NULL OR NOT COALESCE(v_svc_found, false) THEN
      RETURN jsonb_build_object('ok', false, 'code', 'invalid_service');
    END IF;
    IF _hour < COALESCE(s.booking_first_hour, 8) OR _hour > COALESCE(s.booking_last_hour, 17) THEN
      RETURN jsonb_build_object('ok', false, 'code', 'outside_hours');
    END IF;
    IF NOT (extract(isodow FROM _date)::int = ANY (COALESCE(s.booking_days, '{1,2,3,4,5,6}'::int[]))) THEN
      RETURN jsonb_build_object('ok', false, 'code', 'closed_day');
    END IF;
    v_start := (_date + make_time(_hour, 0, 0)) AT TIME ZONE v_tz;
    IF v_start < now() + make_interval(mins => COALESCE(s.booking_min_lead_minutes, 60)) THEN
      RETURN jsonb_build_object('ok', false, 'code', 'past');
    END IF;
    IF _date > (now() AT TIME ZONE v_tz)::date + COALESCE(s.booking_max_days_ahead, 180) THEN
      RETURN jsonb_build_object('ok', false, 'code', 'too_far');
    END IF;
  END IF;

  SELECT count(*) INTO v_techs FROM public.technicians WHERE active;
  v_pool := CASE WHEN COALESCE(s.crew_capacity_enabled, false) THEN GREATEST(1, COALESCE(s.crew_capacity, 1)) ELSE 1 END;
  IF v_techs > 0 THEN v_pool := LEAST(v_pool, v_techs); END IF;

  v_skill_cap := v_pool;
  IF v_skill IS NOT NULL AND v_techs > 0 THEN
    SELECT count(*) INTO v_qualified FROM public.technicians t
      WHERE t.active AND EXISTS (SELECT 1 FROM unnest(t.skills) k WHERE lower(k) = lower(v_skill));
    v_skill_cap := LEAST(v_pool, v_qualified);
  END IF;

  SELECT count(*) INTO v_total FROM public.bookings b
    WHERE b.scheduled_date = _date AND b.scheduled_hour = _hour AND b.status <> 'cancelled'
      AND (_exclude_booking IS NULL OR b.id <> _exclude_booking);

  IF v_skill IS NOT NULL THEN
    SELECT count(*) INTO v_skill_load FROM public.bookings b
      JOIN public.services sv ON sv.slug = b.service_slug
      WHERE b.scheduled_date = _date AND b.scheduled_hour = _hour AND b.status <> 'cancelled'
        AND (_exclude_booking IS NULL OR b.id <> _exclude_booking)
        AND lower(btrim(sv.required_skill)) = lower(v_skill);
  END IF;

  IF v_skill_cap <= 0 THEN
    RETURN jsonb_build_object('ok', false, 'code', 'no_qualified_technician', 'capacity', 0, 'count', v_total);
  END IF;
  IF v_total >= v_pool OR (v_skill IS NOT NULL AND v_skill_load >= v_skill_cap) THEN
    RETURN jsonb_build_object('ok', false, 'code', 'slot_full', 'capacity', v_skill_cap, 'count', v_total);
  END IF;
  RETURN jsonb_build_object('ok', true, 'code', 'ok', 'capacity', v_skill_cap, 'count', v_total);
END;
$$;

CREATE OR REPLACE FUNCTION public.lock_booking_slot(_date date, _hour integer)
RETURNS void LANGUAGE sql VOLATILE SECURITY DEFINER SET search_path = public
AS $$ SELECT pg_advisory_xact_lock(hashtext('booking_slot'), hashtext(_date::text || ':' || _hour::text)); $$;

-- Per-hour availability for a date, using exactly the same rules as reservation.
CREATE OR REPLACE FUNCTION public.get_slot_availability(_date date, _service_slug text)
RETURNS TABLE(hour integer, available boolean, code text, capacity integer, booked integer)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  s public.site_settings%ROWTYPE;
  h integer;
  st jsonb;
BEGIN
  SELECT * INTO s FROM public.site_settings WHERE singleton = true LIMIT 1;
  FOR h IN COALESCE(s.booking_first_hour, 8) .. COALESCE(s.booking_last_hour, 17) LOOP
    st := public.booking_slot_status(_date, h, _service_slug, NULL, true);
    hour := h;
    available := (st->>'ok')::boolean;
    code := st->>'code';
    capacity := NULLIF(st->>'capacity', '')::int;
    booked := NULLIF(st->>'count', '')::int;
    RETURN NEXT;
  END LOOP;
END;
$$;

-- The one booking-creation routine used by website, installation and MCP bookings.
CREATE OR REPLACE FUNCTION public.reserve_booking(
  _user_id uuid, _order_id uuid, _service_slug text, _service_name text,
  _full_name text, _email text, _phone text, _street text, _city text, _state text, _zip text,
  _scheduled_date date, _scheduled_hour integer, _notes text
) RETURNS jsonb
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  st jsonb;
  v_name text;
  v_id uuid;
  v_ref text;
BEGIN
  IF _zip IS NULL OR _zip !~ '^\d{5}$' THEN
    RETURN jsonb_build_object('ok', false, 'code', 'invalid_zip');
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.service_areas WHERE zip = _zip AND active) THEN
    RETURN jsonb_build_object('ok', false, 'code', 'zip_not_covered');
  END IF;
  SELECT name INTO v_name FROM public.services WHERE slug = _service_slug AND published;
  IF v_name IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'code', 'invalid_service');
  END IF;

  PERFORM public.lock_booking_slot(_scheduled_date, _scheduled_hour);
  st := public.booking_slot_status(_scheduled_date, _scheduled_hour, _service_slug, NULL, true);
  IF NOT (st->>'ok')::boolean THEN
    RETURN st;
  END IF;

  INSERT INTO public.bookings (
    user_id, order_id, service_slug, service_name, full_name, email, phone,
    street, city, state, zip, scheduled_date, scheduled_hour, notes
  ) VALUES (
    _user_id, _order_id, _service_slug,
    CASE WHEN _order_id IS NOT NULL AND NULLIF(btrim(_service_name), '') IS NOT NULL THEN left(_service_name, 120) ELSE v_name END,
    _full_name, _email, _phone, _street, _city, _state, _zip,
    _scheduled_date, _scheduled_hour, _notes
  ) RETURNING id, reference INTO v_id, v_ref;

  RETURN jsonb_build_object('ok', true, 'code', 'ok', 'id', v_id, 'reference', v_ref,
    'capacity', st->'capacity', 'count', (st->>'count')::int + 1);
END;
$$;

-- Safety net: any write that adds or moves an active booking is re-checked under the slot lock.
CREATE OR REPLACE FUNCTION public.enforce_booking_capacity()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE st jsonb;
BEGIN
  IF NEW.status = 'cancelled' THEN RETURN NEW; END IF;
  IF TG_OP = 'UPDATE' AND OLD.status <> 'cancelled'
     AND NEW.scheduled_date = OLD.scheduled_date AND NEW.scheduled_hour = OLD.scheduled_hour
     AND NEW.service_slug IS NOT DISTINCT FROM OLD.service_slug THEN
    RETURN NEW;
  END IF;
  PERFORM public.lock_booking_slot(NEW.scheduled_date, NEW.scheduled_hour);
  st := public.booking_slot_status(NEW.scheduled_date, NEW.scheduled_hour, NEW.service_slug, NEW.id, false);
  IF NOT (st->>'ok')::boolean THEN
    RAISE EXCEPTION 'BOOKING_SLOT_FULL: % (capacity %)', st->>'code', COALESCE(st->>'capacity', '0')
      USING ERRCODE = 'P0001';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS bookings_enforce_capacity ON public.bookings;
CREATE TRIGGER bookings_enforce_capacity
  BEFORE INSERT OR UPDATE OF scheduled_date, scheduled_hour, status, service_slug ON public.bookings
  FOR EACH ROW EXECUTE FUNCTION public.enforce_booking_capacity();

-- Capacity is now enforced by the lock + trigger, so multi-crew slots can work.
-- (This also fixes an independent, unrelated bug: the old flat unique index
-- capped every slot at exactly 1 booking regardless of configured crew
-- capacity, so a 2nd booking into a 2-capacity slot used to fail with a raw
-- Postgres unique-violation error instead of respecting the real capacity.)
DROP INDEX IF EXISTS public.bookings_slot_unique;

-- All booking creation goes through the server routine; no direct client inserts.
DROP POLICY IF EXISTS "Users create bookings" ON public.bookings;
REVOKE INSERT ON public.bookings FROM authenticated, anon;

REVOKE ALL ON FUNCTION public.booking_slot_status(date, integer, text, uuid, boolean) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.lock_booking_slot(date, integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.get_slot_availability(date, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.reserve_booking(uuid, uuid, text, text, text, text, text, text, text, text, text, date, integer, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.enforce_booking_capacity() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.booking_slot_status(date, integer, text, uuid, boolean) TO service_role;
GRANT EXECUTE ON FUNCTION public.lock_booking_slot(date, integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.get_slot_availability(date, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.reserve_booking(uuid, uuid, text, text, text, text, text, text, text, text, text, date, integer, text) TO service_role;
