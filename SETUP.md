# Carnival Spin-the-Wheel · Setup checklist

Files: `schema.sql`, `index.html` (customer app), `redeem.html` (staff counter).
Stack: GitHub Pages (static) + Neon Postgres + Neon Auth (Managed Better Auth) + Neon Data API. No servers to run.
SDK: `@neon/neon-js@0.10.2`, loaded from esm.sh with a jsDelivr fallback (checked against Neon docs dated Dec 2026).

## 1. Create the Neon project
1. At console.neon.tech, create a project in the region closest to your visitors. Use Postgres 18 or earlier, because the Data API doesn't support Postgres 19 yet.
2. Keep the default `neondb` database and `production` branch. Auth and the Data API are both configured per branch, so do steps 2–3 on the same branch.

## 2. Enable Neon Auth and the Data API
1. **Auth → enable Managed Better Auth.**
   - Turn on **Sign-up and Sign-in with Email** (Email OTP works through this).
   - **Google:** enable the Google provider. Neon's shared credentials are fine for testing. For the live event, add your own Google OAuth client and paste the redirect URI Neon shows into Google Cloud Console.
   - **Trusted domains:** add `https://<your-github-username>.github.io` (plus a custom domain if you use one). Add `http://localhost:8080` for local testing. Sign-in redirects fail for origins that aren't on this list.
   - **Email:** for real traffic, set a custom SMTP provider. The shared sender is meant for development only.
   - Copy the **Auth URL** (`https://ep-….neonauth.<region>.aws.neon.tech/neondb/auth`).
2. **Postgres database → Data API → Enable.** Tick **Use Neon Auth** and **Grant public schema access**.
   - Copy the **API URL** (`https://ep-….apirest.<region>.aws.neon.tech/neondb/rest/v1`).
   - If you restricted CORS in the Data API settings, add your GitHub Pages origin.

## 3. Run `schema.sql`
1. Open `schema.sql` and change the staff PIN in **section 9** (`carnival_set_staff_pin('482913')`). Use 6 or more characters.
2. Adjust the prizes in **section 1** if needed: `weight` sets the odds and `remaining` sets the stock (`NULL` means unlimited). Keep at least one unlimited prize.
3. Paste the whole file into the Neon **SQL Editor** and run it. The script is safe to re-run.
4. Go back to **Data API** and click **Refresh schema cache**. Do this after every schema change.

## 4. Configure the two HTML files
At the top of the `<script>` in **both** `index.html` and `redeem.html`, set:
- `NEON_AUTH_URL` and `NEON_DATA_API_URL` to the values from step 2.
- `EVENT_NAME`, plus `ENABLE_GOOGLE_LOGIN` and `ENABLE_EMAIL_OTP_LOGIN` if you want to hide one sign-in method.

In `index.html` only, check that the `PRIZES` array `id`s match `carnival_prizes.id` in `schema.sql`. That array sets only the wheel's labels and colours. The winner, odds and stock come from the database.

Test locally with `npx serve -l 8080 .` (or `python3 -m http.server 8080`) and open `http://localhost:8080`.

## 5. Publish on GitHub Pages
1. Create a repository, for example `carnival`, and push `index.html` and `redeem.html` to the root of `main`. Don't publish `schema.sql`, since it contains your PIN.
2. In the repository, go to **Settings → Pages → Source: Deploy from a branch → `main` / root**.
3. The site goes live at `https://<user>.github.io/carnival/`. Make sure that origin is in the Neon Auth trusted domains (step 2).
4. Print a QR code that points to `…/carnival/` for visitors. Give booth staff `…/carnival/redeem.html`. Each staff member signs in once with Google or an email code, then enters the PIN.

Before the event, do a test run. Spin once, refresh mid-spin, sign in again, try the same phone number from a second account, and redeem the coupon twice from `redeem.html`. Then clear the test rows with `DELETE FROM carnival_spins;` and restore stock with `UPDATE carnival_prizes SET remaining = …`.

---

### Why some of the logic lives in Postgres
GitHub Pages serves every file publicly, so anyone can read and edit the JavaScript in their own browser. Three parts of the original brief would be bypassable if they ran in the browser, so they run in the database instead:

| Brief asked for | Problem on a static site | What this build does |
|---|---|---|
| Weighted randomness in JS, then insert the result | Anyone could call the Data API and insert "Smart Watch" for themselves | `carnival_claim_spin()` (a SECURITY DEFINER function) picks the prize with a cryptographic RNG, checks stock, creates the coupon and inserts the row in one transaction. Customers have **no INSERT/UPDATE privilege** on the table. |
| `STAFF_PIN` constant in `redeem.html` | "View source" would show the PIN to everyone | The PIN is stored only as a bcrypt hash in Postgres. Staff functions check it server-side, and an account is locked for 15 minutes after 5 wrong PINs. Staff must also be signed in. |
| Staff RLS lookup/update policy | Every browser request arrives as the same `authenticated` role, and an RLS policy can't see a typed PIN | Staff lookup and redemption go through `carnival_staff_lookup()` / `carnival_staff_redeem()`. The redeem is a single conditional UPDATE, so a coupon can't be claimed twice even from two counters at once. |

The RLS policies you asked for are in place: SELECT and INSERT require `auth.user_id() = user_id`. INSERT is also not granted at all, as defence in depth. `UNIQUE` constraints on `user_id`, `phone` and `coupon_code` enforce one spin per account and per phone at the database level.

**Anti-cheat:** the spin is saved by the RPC call that fires the instant **SPIN NOW** is tapped. The wheel only animates toward a result the server has already stored, so refreshing mid-spin shows the saved prize.

**Privacy:** if someone enters a phone number that has already been used, they see the prize but only a masked coupon (`CARNIVAL-•••7K`). This stops a stranger who knows your number from copying your coupon. The real owner sees the full code after signing in, and staff can look it up by phone.

**Remaining limits:** a determined person with several email accounts *and* several SIM numbers can still spin more than once, because phone numbers aren't OTP-verified (SMS OTP costs money in India). Staff should check that the name and mobile number on the coupon match the person at the counter.

### Sign-up order and one spin per phone

- Players **sign in first** (email code or Google), then enter their **name and mobile number** (both required to unlock the spin) and can tick an optional box: "Yes, Oli Ohh can send me future coupons and offers by WhatsApp, SMS or email." `carnival_register()` saves this to `carnival_players` (`marketing_consent`, `consent_at`), even if the person never spins. The dashboard shows "Offers OK" on those people, and the CSV has "Offers consent" and "Consent given at" columns. The box starts unticked and is optional, so only send offers to people marked Yes. Existing projects: apply `migration-2026-12-09-consent.sql`.
- Each browser gets a random **device ID** (kept in localStorage and a cookie) that is stored with every spin. If a second Google or email account signs in on the same phone, the app shows "You've already played!" and the database refuses the spin.
- Limits: a private/incognito window or clearing the browser's data gives a new device ID, so this stops casual account-switching, not a determined person. Staff who test on their own phone will be blocked after one spin there too.
- Existing projects can apply `migration-2026-12-08-device.sql` instead of re-running all of `schema.sql` (it leaves the staff PIN alone).

To export everyone who registered:

```sql
SELECT p.full_name, p.phone, p.email, p.marketing_consent, p.consent_at, p.created_at, s.prize_label, s.coupon_code
  FROM carnival_players p LEFT JOIN carnival_spins s USING (user_id)
 ORDER BY p.created_at;
```

### Staff dashboard (`dashboard.html`)

Log in with a **username and password** (no Google sign-in or PIN). The page shows every spin (name, mobile, prize, coupon, time, redeemed or not), how much of each prize is left, and people who registered but haven't spun yet. It refreshes every 30 seconds, has search and filters, downloads a CSV, and logs out after 10 minutes idle or when the tab is closed.

- The login is checked by `carnival_admin_login()` in Postgres. Only a bcrypt hash of the password is stored; the HTML holds no credentials. A login gives a random session token that expires after 12 hours.
- 5 wrong passwords lock that username for 15 minutes.
- To set or change the login, run this in the Neon SQL Editor (the username is not case-sensitive; the password is). Changing it logs out everyone:
  ```sql
  SELECT carnival_set_admin_password('admin', 'a-new-strong-password');
  ```
- Existing projects can apply `migration-2026-12-08-dashboard.sql`.

### Daily prize limits (2-day event)

| Prize type | Per day | Event total | Wheel prizes that share the limit |
|---|---|---|---|
| Free pasta | 30 | 60 | free packet, push-ups, reel + story, post a pic |
| Buy 1 Get 1 | 40 | 80 | buy 1 get 1 |
| 10% off | 50 | 100 | 10% off online, 10% off code |

A "day" is the calendar day in India time (midnight IST). Once a type hits today's limit it is skipped in the draw until midnight, and "Better luck next time" fills in. The event totals stop a third day from giving more. Change limits in the SQL Editor, for example:

```sql
UPDATE carnival_prize_groups SET daily_cap = 35, total_cap = 70 WHERE id = 'free_pasta';
```

### Deleting a customer (dashboard)

Each customer on the dashboard has a **Delete** button (tap twice to confirm). It removes their details and spin, matched by mobile number, so they can sign in and play again. Any prize they won goes back into today's and the 2-day limit automatically, because limits are counted from saved spins. If their coupon was already redeemed, that record is removed too, so check before deleting. On the customer's phone the "already played" screen clears as soon as they sign in again.

### 10% off website codes

10% off winners get a code from a fixed list of 100 (`OLIOHH10-XXXXX`) kept in `carnival_coupon_pool`. Add all 100 to the oliohh.in Shopify store as one 10% discount so they work at checkout. A code counts as given while a spin holds it, so deleting that customer on the dashboard frees the code for the next 10% off winner. If every code is given out, the 10% off prizes stop being drawn. The dashboard lists every code with who has it and can download them as a CSV.

The code list is **not** in this public repo, because anyone could use the codes. Get it from the dashboard. To add more codes: `SELECT carnival_fill_coupon_pool('off10', 150);` (then add the new ones to Shopify).

### Prizes spread across the day (Dec 9)

- About **1 in 3 spins** lands on "Better luck next time" (weight 48 of 144). Push-up, reel and pic challenges have their own limit of **60 a day / 120 total** (group `challenge`); the plain free pasta packet keeps 30 a day.
- Each day's limit (30 free pasta, 60 challenges, 40 Buy 1 Get 1, 50 10% off) is **paced over the event hours** in `carnival_settings` (default 11:00 to 22:00 India time). At any moment a prize can only have gone out in proportion to the time passed, plus 2 spare (`pace_buffer`). If a prize is ahead of schedule, that spin gives one of the other prizes or "Better luck next time". Example: at 1 PM (2 of 11 hours) at most 30 × 2/11 + 2 = 7 free pastas.
- Change the hours: `UPDATE carnival_settings SET day_start = '10:00', day_end = '21:00';`
- Existing projects: apply `migration-2026-12-09-pacing.sql`.

### Testing before the event (19 and 20 Dec 2026)

- Test freely before 19 Dec. Test spins count against the limits and hold 10% off codes until cleared, so before the event open the staff dashboard and use **Clear all test data** (type RESET). It deletes every spin and registration: all limits and codes come back, and test phones can play again.
- The button only works before `carnival_settings.event_start` (19 Dec, India date) and disappears from that day, so it can't be used by mistake during the event.
- The 10% off codes on oliohh.in only work from 19 to 26 Dec, so test codes can't be used on the website early.
- Existing projects: apply `migration-2026-12-09-test-reset.sql`.

### Gender and challenges (Dec 9)

- The details screen asks for gender (Male / Female / Prefer not to say, required). Saved in `carnival_players.gender`, shown on the dashboard and in the CSV.
- Challenge prizes depend on it (`carnival_prize_weight`): **male** players can get the **push-up** challenge; **female** and "prefer not to say" players get the **reel or pic** post challenge instead. Overall odds stay the same, and all challenges share the 60-a-day limit.
- Existing projects: apply `migration-2026-12-09-gender.sql`.

## Anti-cheat rules (Dec 2026)

Enforced in the database, so they also apply to anyone calling the API directly:

- **One spin per real inbox.** Only verified emails (email code or Google) can play. `name.surname+1@gmail.com`, `namesurname@gmail.com` and `n.a.m.e@gmail.com` count as the same inbox. Throwaway inbox services (mailinator, yopmail, temp-mail …) are blocked.
- **One spin per mobile number and per phone/browser** (as before). Obvious fake numbers (9999999999, 9876543210, 9898989898 …) are rejected.
- **No skipping the details step**: the spin only works after name, mobile and gender are saved for that account.
- **Event window**: nobody can register or spin after `carnival_settings.event_end` (20 Dec 2026, India time). Returning players can still see their coupon.
- **Staff PIN guessing**: 5 wrong PINs per account per 15 min, and after 30 wrong PINs from all accounts in 15 min only staff accounts that already logged in that day can try.
- **Stall QR key (optional, off by default)**: `UPDATE carnival_settings SET venue_key = 'SORBET7' WHERE id = 1;` then print a QR for `https://vtc-apps.github.io/oliohh-carnival-game/?k=SORBET7`. Without the key the game says "scan the QR code at the stall". Turn off with `venue_key = NULL`.
