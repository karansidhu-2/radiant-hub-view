# Radiant Hub View — Reliability and Security Improvement Plan

## Goal
Improve the existing website without rebuilding it: preserve its blue-and-white identity, working features, public product photos, MCP integration, and Vercel deployment setup. Do not deploy, purchase services, or add fabricated customer activity.

## Priorities
1. **Establish the baseline.** Map existing routes, data flows, migrations, tests, and current runtime/build signals. Confirm which database migrations are already applied before making schema changes.
2. **Make bookings and checkout consistent and atomic.** Route website, installation, and MCP bookings through one server/database reservation flow. Validate service, active ZIP, configured hours/days/time zone, date/time range, past-time rules, and service-specific crew capacity on the server. Make reservations concurrency-safe. Rework checkout so server-derived prices, stock, order items, and any installation booking succeed or roll back together.
3. **Close verified security gaps without removing features.** Fix caller-controlled order totals/stock/status, guest-record claiming, admin revocation, review eligibility and private reviewer details, public sales aggregates, public queue processors, quote-lead abuse, role lookups, cleanup RPC access, and unsafe CSV exports. Keep product photos publicly viewable while narrowing storage access to intended catalog assets and limiting writes to administrators.
4. **Prepare payment collection.** Check whether a payment provider is already integrated and determine the supported path for card and Apple Pay. Keep the existing order flow; do not activate a provider, change paid-plan settings, or handle live payments until required approval and account setup are complete.
5. **Improve reliability and usability in place.** Inspect public, customer, and admin flows; fix verified navigation/data issues and ensure important admin views have real loading, populated, empty, error, and retry states. Improve mobile/accessibility issues found during checks without redesigning stable pages. Add demo fixtures only if they can be isolated from real customer records.
6. **Verify and report.** Add focused tests for booking validation, capacity and concurrency, MCP parity, checkout/stock, access control, and queue authentication. Run typecheck, lint, all tests, production build, and desktop/mobile route smoke checks. Verify migration status and a fresh security scan; clearly list anything blocked by unavailable credentials or services.

## Technical approach
- Preserve TanStack Start, Lovable Cloud, existing Vercel files, and current UI conventions.
- Use a single database transaction/RPC for shared booking reservation and transactional checkout; keep frontend checks informational only.
- Add new migration files rather than rewriting applied migrations. Keep migration source and generated schema/types aligned.
- Keep privileged credentials server-only; protect public endpoints at the handler and use fail-closed rate limiting for sensitive actions.
- Do not report a migration as applied, a test as passing, or deployment as complete unless verified.

## Completion criteria
Valid and invalid booking cases, a full slot, concurrent attempts for the last slot, and MCP booking use the same server-side rules; checkout does not accept client prices or oversell; verified security findings are fixed or explicitly documented as blocked; existing major routes and mobile layouts remain usable; automated checks pass or have their actual blockers reported. No deployment is performed.