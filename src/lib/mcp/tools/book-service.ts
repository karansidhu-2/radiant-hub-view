import { defineTool, type ToolContext } from "@lovable.dev/mcp-js";
import { z } from "zod";

// Maps reserve_booking()'s jsonb error codes to a message the MCP caller/agent
// can show directly. Keep in sync with booking_slot_status() in
// supabase/migrations/20260805100000_shared_booking_reservation.sql.
const CODE_MESSAGES: Record<string, string> = {
  invalid_zip: "That ZIP code doesn't look valid.",
  zip_not_covered: "That ZIP code is not in our service area.",
  invalid_service: "That service isn't available for booking.",
  invalid_time: "Please provide a valid date and hour.",
  outside_hours: "That hour is outside our booking hours.",
  closed_day: "We don't take bookings on that day of the week.",
  past: "That time is too soon — please pick a later slot.",
  too_far: "That date is too far in advance to book yet.",
  no_qualified_technician: "No technician is currently qualified for that service.",
  slot_full: "That time slot is fully booked. Please pick another.",
};

export default defineTool({
  name: "book_service",
  title: "Book an HVAC service",
  description: "Book an HVAC service appointment for the signed-in user at a given date and hour (8-18, 24h). Verifies the ZIP is in the service area.",
  inputSchema: {
    full_name: z.string().min(2).max(80),
    email: z.string().email(),
    phone: z.string().min(7).max(20),
    street: z.string().min(3).max(120),
    city: z.string().min(2).max(60),
    state: z.string().min(2).max(20),
    zip: z.string().regex(/^\d{5}$/),
    service_slug: z.string().max(80).nullable().optional(),
    service_name: z.string().min(2).max(120),
    scheduled_date: z.string().regex(/^\d{4}-\d{2}-\d{2}$/).describe("YYYY-MM-DD"),
    scheduled_hour: z.number().int().min(8).max(18).describe("Hour 8-18 (24h)"),
    notes: z.string().max(1000).optional().nullable(),
  },
  annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false },
  handler: async (input, ctx) => {
    if (!ctx.isAuthenticated()) {
      return { content: [{ type: "text", text: "Not authenticated" }], isError: true };
    }
    // Rate limit per authenticated MCP caller (defence against runaway agents / stolen tokens).
    try {
      const { rateLimit } = await import("@/lib/rate-limit.server");
      await rateLimit("mcp.book_service", {
        max: 5, windowSeconds: 60,
        extra: ctx.getUserId(), actorUserId: ctx.getUserId(),
      });
    } catch (e) {
      const msg = e instanceof Error ? e.message : "Rate limited";
      return { content: [{ type: "text", text: msg }], isError: true };
    }

    // IMPORTANT: this no longer inserts into `bookings` directly. All booking
    // creation (website, checkout installation, MCP) now goes through the one
    // shared `reserve_booking()` database function, which atomically checks
    // business hours/days/lead time/capacity under an advisory lock and
    // inserts in the same transaction - closing the race where two concurrent
    // bookers could both pass a check-then-insert capacity check. We call it
    // via the service-role client (not the caller's own token) because
    // reserve_booking() is restricted to service_role, but we still pass the
    // authenticated caller's own user id through explicitly so the booking is
    // correctly attributed to them.
    const { supabaseAdmin } = await import("@/integrations/supabase/client.server");
    const userId = ctx.getUserId();

    const { data, error } = await supabaseAdmin.rpc("reserve_booking", {
      _user_id: userId,
      _order_id: null,
      _service_slug: input.service_slug ?? null,
      _service_name: input.service_name,
      _full_name: input.full_name,
      _email: input.email,
      _phone: input.phone,
      _street: input.street,
      _city: input.city,
      _state: input.state,
      _zip: input.zip,
      _scheduled_date: input.scheduled_date,
      _scheduled_hour: input.scheduled_hour,
      _notes: input.notes ?? null,
    });

    if (error) {
      return { content: [{ type: "text", text: error.message }], isError: true };
    }
    const result = data as { ok: boolean; code: string; id?: string; reference?: string };
    if (!result?.ok) {
      const msg = CODE_MESSAGES[result?.code] ?? "Unable to book that slot. Please try another time.";
      return { content: [{ type: "text", text: msg }], isError: true };
    }

    try {
      const { logRpcAudit } = await import("@/lib/rpc-audit.server");
      await logRpcAudit({
        event: "mcp.book_service.success", outcome: "success",
        entity_type: "booking", entity_id: result.id, actor_user_id: userId,
        metadata: { service_slug: input.service_slug ?? null, scheduled_date: input.scheduled_date, scheduled_hour: input.scheduled_hour },
      });
    } catch { /* never block on audit */ }

    return {
      content: [{ type: "text", text: `Booking confirmed. Reference: ${result.reference}` }],
      structuredContent: { reference: result.reference, id: result.id },
    };
  },
});
