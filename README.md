# Support Hub — সবাই সবাইকে সাপোর্ট করো

Support each other, grow together. Share your Facebook, YouTube, Instagram, TikTok, LinkedIn, GitHub, X, Telegram, WhatsApp, Pinterest or website link. Ask for the support you need — Follow, Subscribe, Like, Comment, Share, View/Watch, Connect, Star or Visit — support others, earn points, and run featured follower campaigns. Includes Monetag/Adsterra ad slots, global country/language selector, small platform icons, Buy Points at the top (bKash for Bangladesh; Binance Pay / PayPal `mdovkhan01@gmail.com` elsewhere), and screenshot-proof points (admin approves = +1 point).

## Login + shared database (Supabase, free)

The app uses Supabase for email login/signup, profiles/points, links, campaigns, and screenshot proofs (private Storage bucket). The config in `index.html`/`admin.html` is already set to the live project `https://txeaqsbgbbmwkcpkhyzz.supabase.co` (publishable key only). If the config values are ever removed/placeholder again, it gracefully runs in **local demo mode** (data only in that browser, admin PIN `1234`) and shows a "Database এখনো connect হয়নি" message. The SQL in step 2 must still be run once in that project's SQL Editor before login/data will work.

### Exact setup steps
1. Go to https://supabase.com → sign in → **New project** (free plan). Name it e.g. `support-hub`, set a strong database password (save it in the vault, never in code), pick the closest region, create.
2. In the project, open **SQL Editor → New query**, paste the whole of [`supabase-setup.sql`](supabase-setup.sql), and click **Run**. This creates the tables (`profiles`, `links`, `campaigns`, `proofs`, `point_transactions`), Row Level Security policies, the atomic point RPCs (`create_campaign`, `approve_campaign`, `reject_campaign` with refund, `approve_proof` +1 point, `reject_proof`, `give_points`), the private `proofs` storage bucket + its policies, the signup trigger (new user = 50 starting points), and the two seed Affiliate Launch Lab links.
3. **Authentication → Providers → Email**: make sure Email is enabled. (Optional, for the easiest start: turn **Confirm email** off so users can log in immediately after signup; if it stays on, users must click the confirmation link in their email first — the app tells them this.)
4. **Authentication → URL Configuration**: set **Site URL** to the live site, e.g. `https://klankhan451-source.github.io/support-hub/`, and add the same URL under **Redirect URLs**.
5. **Project Settings → API**: copy **Project URL** and the **anon / publishable** key. Paste them into the clearly marked config at the top of **both** `index.html` and `admin.html`:
   ```js
   window.SUPABASE_URL = 'https://YOUR-PROJECT.supabase.co';
   window.SUPABASE_ANON_KEY = 'YOUR-ANON-PUBLISHABLE-KEY';
   ```
   ⚠️ Never paste the `service_role` / secret key into these files — only the anon/publishable key is safe in the browser; RLS protects the data.
6. Re-upload `index.html` + `admin.html` to GitHub (see below) and open the live site. The login card should no longer show the "not connected" message.
7. Create the owner account: on the live site, **Sign up** with the owner's email + password (this creates the profile with 50 points). Then in Supabase **SQL Editor** run (with the real email):
   ```sql
   update public.profiles set is_admin = true where email = 'OWNER_EMAIL_HERE';
   ```
8. Open `admin.html`, log in with that email/password. Only `is_admin` users can open the panel. From there the owner can approve/reject screenshot proofs (+1 point on approve), approve/reject links, approve/reject campaigns (reject refunds the points), and give points to any user (e.g. after verifying a bKash/PayPal/Binance payment screenshot on WhatsApp).

### How data flows once connected
- Visitor signs up/logs in (email + password) → profile with 50 points.
- Submitting a link inserts it as **pending**; it becomes public only after admin approval.
- Creating a campaign deducts points atomically and inserts it **pending**; admin approval features it, rejection refunds the points.
- Screenshot proof uploads to the private `proofs` bucket (`proofs/<user-id>/...`) with a `proofs` row **pending**; admin sees a signed image URL, approves (+1 point, +1 support count) or rejects (no point, user may resubmit). One live proof per user per link is enforced in the database.
- Points can never be edited directly from the browser — only through the RPCs above.

## Run locally
Open `index.html` in a browser. Without Supabase config it uses localStorage demo data; with config it talks to the shared database.

## Publish free on GitHub Pages
1. Create a GitHub repository, for example `support-hub`.
2. Upload all files in this folder (`index.html`, `admin.html`, `logo.svg`, `README.md`, `supabase-setup.sql`).
3. Repository → Settings → Pages → Deploy from a branch → `main` / root → Save.
4. Your site will be at `https://YOUR-USERNAME.github.io/support-hub/` and the owner panel at `.../support-hub/admin.html`.

## Ads
Paste Monetag/Adsterra code into the two marked ad slots in `index.html`. Follow the ad network and social-platform rules; support must be real and voluntary — no fake followers, and follower counts are a campaign target, never a guarantee.

## Honest limits
- Until the Supabase URL + anon key are pasted in and the SQL is run, this is a browser-local prototype: other people's submissions will not reach the admin.
- The local-demo admin PIN (`1234`) is not real security; real protection is Supabase login + `is_admin` + RLS once connected.
- Spam protection (captcha/rate limits) and email-confirmation policy should be reviewed before inviting users at scale.
