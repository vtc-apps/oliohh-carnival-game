# Oliohh Carnival Game

Spin-the-wheel prize game for the Oliohh Carnival. It is a static site on GitHub Pages, backed by Neon (Postgres + Managed Better Auth + Data API).

- `index.html`: visitor app. Sign in, register name and mobile number, spin once, then save the coupon on WhatsApp.
- `redeem.html`: prize-counter page for staff. Staff sign in and enter the PIN to look up and redeem coupons.
- `counter.html`: stall counter for staff (same login as the dashboard). Billing (one tap per item, Cash or UPI, Save), coupon redeem, and a day-end report with cash/UPI totals, items sold and stock left. Prices and items are in the `carnival_pos_items` table (`migration-2026-12-20-counter.sql`).
- `schema.sql`: database setup (already applied to the Neon project `oliohh-carnival-game`).
- `SETUP.md`: deployment checklist and security notes.

The staff PIN lives only in the database as a bcrypt hash. The value in `schema.sql` is a placeholder; the live PIN was set separately. To change it, run `SELECT public.carnival_set_staff_pin('new-pin');` in the Neon SQL Editor.
